"""Album recommendations from the 5,000-album catalogue (S4-02).

A simple, explainable score. For each catalogue album the user does not have
(same release or same Discogs master), every album in their collection and
wishlist adds what the two share:

- the same artist: :data:`ARTIST_WEIGHT`;
- each shared style: its rarity in the catalogue (inverse document frequency),
  so a shared "Krautrock" counts more than a shared "Pop Rock";
- each shared genre: :data:`GENRE_FACTOR` times its rarity.

The library album that adds the most gives the reason ("More by Fleetwood
Mac", "Same style as Rumours (Soft Rock)"). At most :data:`PER_ARTIST` albums
per artist are returned, and ties go to the more collected album.

Genres and styles come from ``datasets/catalogue_metadata_5k.csv``, written
by ``scripts.fetch_catalogue_metadata``; popularity (``have``) from the album
list ``datasets/reference_albums_5k.csv``.
"""

import csv
import math
import re
from collections import Counter
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

ARTIST_WEIGHT = 3.0
GENRE_FACTOR = 0.5
PER_ARTIST = 2
DEFAULT_METADATA = Path("datasets/catalogue_metadata_5k.csv")
DEFAULT_ALBUM_LIST = Path("datasets/reference_albums_5k.csv")


class CatalogueError(RuntimeError):
    """Raised when the catalogue metadata is missing or unreadable."""


def artist_key(name: str) -> str:
    """Compare artists without case, a leading "The", Discogs' ``(2)`` or
    ``*`` marks and spacing."""
    name = re.sub(r"\s*\(\d+\)|\*", "", name.casefold())
    name = re.sub(r"^the\s+", "", name.strip())
    return re.sub(r"\s+", " ", name)


def _split(value: str) -> frozenset[str]:
    return frozenset(v.strip() for v in value.split(";") if v.strip())


@dataclass(frozen=True)
class CatalogueAlbum:
    release_id: str
    master_id: str
    artist: str
    title: str
    year: int | None
    genres: frozenset[str]
    styles: frozenset[str]
    cover_url: str | None
    have: int = 0
    """Discogs users who own it: the tie-break."""

    @property
    def artist_key(self) -> str:
        return artist_key(self.artist)


@dataclass(frozen=True)
class LibraryAlbum:
    """An album in the user's collection or wishlist, as the app knows it."""

    release_id: str
    title: str = ""
    artist: str = ""
    genres: frozenset[str] = frozenset()
    styles: frozenset[str] = frozenset()


@dataclass(frozen=True)
class Recommendation:
    album: CatalogueAlbum
    score: float
    reason: str
    because: LibraryAlbum
    shared_artist: bool
    shared_styles: tuple[str, ...]
    shared_genres: tuple[str, ...]


@dataclass
class _Match:
    score: float = 0.0
    best: float = -1.0
    because: LibraryAlbum | None = None
    artist: bool = False
    styles: tuple[str, ...] = ()
    genres: tuple[str, ...] = ()


class Catalogue:
    def __init__(self, albums: Iterable[CatalogueAlbum]) -> None:
        self.albums = list(albums)
        self._by_release = {a.release_id: a for a in self.albums}
        n = max(1, len(self.albums))
        styles = Counter(s for a in self.albums for s in a.styles)
        genres = Counter(g for a in self.albums for g in a.genres)
        self._style_weight = {s: math.log(n / c) + 1 for s, c in styles.items()}
        self._genre_weight = {
            g: GENRE_FACTOR * (math.log(n / c) + 1) for g, c in genres.items()
        }

    def __len__(self) -> int:
        return len(self.albums)

    def get(self, release_id: str) -> CatalogueAlbum | None:
        return self._by_release.get(release_id)

    def _known(self, item: LibraryAlbum) -> LibraryAlbum:
        """``item`` with the catalogue's metadata when the album is in it."""
        album = self.get(item.release_id)
        if album is None:
            return item
        return LibraryAlbum(
            item.release_id,
            item.title or album.title,
            album.artist,
            album.genres | item.genres,
            album.styles | item.styles,
        )

    def recommend(
        self, library: Iterable[LibraryAlbum], limit: int = 20
    ) -> list[Recommendation]:
        items = [self._known(i) for i in library]
        if not items:
            return []
        owned_releases = {i.release_id for i in items}
        owned_masters = {
            a.master_id
            for i in items
            if (a := self.get(i.release_id)) is not None and a.master_id
        }
        artists = {artist_key(i.artist) for i in items if i.artist}
        matches: dict[str, _Match] = {}
        for album in self.albums:
            if album.release_id in owned_releases or (
                album.master_id and album.master_id in owned_masters
            ):
                continue
            match = _Match()
            key = album.artist_key
            for item in items:
                same_artist = bool(item.artist) and artist_key(item.artist) == key
                styles = tuple(sorted(album.styles & item.styles))
                genres = tuple(sorted(album.genres & item.genres))
                gain = (
                    (ARTIST_WEIGHT if same_artist else 0.0)
                    + sum(self._style_weight.get(s, 1.0) for s in styles)
                    + sum(self._genre_weight.get(g, GENRE_FACTOR) for g in genres)
                )
                if gain <= 0:
                    continue
                match.score += gain
                if gain > match.best:
                    match.best, match.because = gain, item
                    match.artist, match.styles, match.genres = (
                        same_artist,
                        styles,
                        genres,
                    )
            if match.because is not None:
                matches[album.release_id] = match
        ranked = sorted(
            matches.items(),
            key=lambda kv: (-kv[1].score, -self._by_release[kv[0]].have, kv[0]),
        )
        results: list[Recommendation] = []
        per_artist: Counter[str] = Counter()
        for release_id, match in ranked:
            album = self._by_release[release_id]
            if per_artist[album.artist_key] >= PER_ARTIST:
                continue
            per_artist[album.artist_key] += 1
            results.append(
                Recommendation(
                    album,
                    round(match.score, 3),
                    _reason(album, match, artists),
                    match.because,
                    match.artist,
                    match.styles,
                    match.genres,
                )
            )
            if len(results) >= limit:
                break
        return results


def _reason(album: CatalogueAlbum, match: _Match, artists: set[str]) -> str:
    because = match.because
    assert because is not None
    title = because.title or "an album you have"
    if match.artist or album.artist_key in artists:
        return f"More by {album.artist}"
    if match.styles:
        return f"Same style as {title} ({', '.join(match.styles[:2])})"
    return f"Same genre as {title} ({', '.join(match.genres[:2])})"


def load_catalogue(
    metadata: Path = DEFAULT_METADATA, album_list: Path = DEFAULT_ALBUM_LIST
) -> Catalogue:
    try:
        with metadata.open(newline="", encoding="utf-8") as file:
            rows = list(csv.DictReader(file))
    except OSError as error:
        raise CatalogueError(f"No catalogue metadata at {metadata}.") from error
    have: dict[str, int] = {}
    try:
        with album_list.open(newline="", encoding="utf-8") as file:
            for row in csv.DictReader(file):
                value = (row.get("have") or "").strip()
                if value.isdigit():
                    have[row["release_id"]] = int(value)
    except OSError:
        pass  # Popularity is only the tie-break.
    albums = []
    for row in rows:
        year = (row.get("year") or "").strip()
        albums.append(
            CatalogueAlbum(
                release_id=row["release_id"].strip(),
                master_id=(row.get("master_id") or "").strip(),
                artist=row["artist"].strip(),
                title=row["title"].strip(),
                year=int(year) if year.isdigit() else None,
                genres=_split(row.get("genres") or ""),
                styles=_split(row.get("styles") or ""),
                cover_url=(row.get("cover_url") or "").strip() or None,
                have=have.get(row["release_id"].strip(), 0),
            )
        )
    return Catalogue(albums)
