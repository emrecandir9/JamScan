"""Collect Discogs photos of physical covers for the S3-04 evaluation.

Two sets, both independent of the S3-03 tuning videos:

- ``known``: a seeded sample of albums in the 5k index. For each, the primary
  image of a pressing other than the master's main release is used, so it is
  not the picture the index was built from (the master's primary image).
  Pictures with the same Discogs file name as the reference, or that look the
  same, are skipped.
- ``unknown``: popular Discogs masters that are not in the index (neither the
  master nor the artist + title), picked the same way.

Output::

    <output>/images/<key>.jpg
    <csv>     key,set,release_id,master_id,artist,title,image_url,label

``label`` stays empty: it is filled in by eye (photo, scan or reject) before
any recognition is run. Albums already in the CSV with an image on disk are
skipped, so an interrupted run is resumed by starting it again.

Example::

    python -m scripts.collect_eval_photos --output data/eval_s3_04 \\
        --index ../../JamScan/backend/data/feature_index_5k

Requires ``DISCOGS_TOKEN`` in the environment.
"""

import argparse
import base64
import binascii
import io
import json
import os
import random
import re
import sys
import unicodedata
from pathlib import Path
from urllib.parse import urlencode, urlsplit

import httpx
import numpy as np
from PIL import Image, ImageOps

from scripts.fetch_master_covers import (
    DiscogsClient,
    primary_image_url,
    read_csv,
    write_csv,
)

COLUMNS = (
    "key",
    "set",
    "release_id",
    "master_id",
    "artist",
    "title",
    "image_url",
    "label",
    "genre",
    "note",
)
GENRES = (
    "Rock",
    "Electronic",
    "Jazz",
    "Hip Hop",
    "Pop",
    "Funk / Soul",
    "Classical",
    "Reggae",
    "Latin",
    "Blues",
)
SAME_PICTURE_CORRELATION = 0.97


def discogs_file_name(uri: str) -> str:
    """The stored file name inside a Discogs image URL, e.g.
    ``R-2607424-1630601087-1199.jpeg``, or ``""`` when it cannot be read.

    The URL ends with base64 of ``s3://discogs-database-images/<name>``, split
    over several path segments after the resize options (which contain ``:``).
    """
    segments = urlsplit(uri).path.strip("/").split("/")[1:]  # drop the signature
    encoded = "".join(s for s in segments if ":" not in s).rsplit(".", 1)[0]
    try:
        decoded = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4))
    except (binascii.Error, ValueError):
        return ""
    return decoded.decode("utf-8", "replace").rsplit("/", 1)[-1]


def pick_pressing(
    discogs: DiscogsClient,
    master_id: str,
    versions: int = 10,
    avoid: frozenset[str] | set[str] = frozenset(),
) -> tuple[str, str] | None:
    """``(release id, image url)`` of a pressing whose primary picture is not
    the master's primary picture nor one of the file names in ``avoid``,
    preferring one that is not the main release; ``None`` when there is
    none."""
    master = discogs.json(f"/masters/{master_id}")
    reference = primary_image_url(master)
    skip = {"", *avoid}
    if reference:
        skip.add(discogs_file_name(reference))
    main = str(master.get("main_release") or "")
    listed = discogs.json(f"/masters/{master_id}/versions?per_page={versions}")
    candidates = [
        v
        for v in listed.get("versions") or []
        if isinstance(v, dict)
        and isinstance(v.get("thumb"), str)
        and v["thumb"].startswith("https://")
        and discogs_file_name(v["thumb"]) not in skip
    ]
    candidates.sort(key=lambda v: str(v.get("id")) == main)  # main release last
    for version in candidates:
        try:
            url = primary_image_url(discogs.json(f"/releases/{version['id']}"))
        except httpx.HTTPStatusError:
            continue  # a release that is gone: try the next one
        if url and discogs_file_name(url) not in skip:
            return str(version["id"]), url
    return None


def _normalise(text: str) -> str:
    """Compare names across Discogs spellings: no accents, case, punctuation,
    ``*`` marks or ``(2)`` numbers that tell artists of the same name apart."""
    text = unicodedata.normalize("NFKD", text)
    text = "".join(c for c in text if not unicodedata.combining(c)).casefold()
    text = re.sub(r"\(\d+\)", " ", text)
    return " ".join(re.sub(r"[^\w\s]", " ", text).split())


def split_title(title: str) -> tuple[str, str]:
    """``"Artist - Title"`` from a search result, as ``(artist, title)``."""
    artist, _, album = title.partition(" - ")
    return artist.strip(), album.strip()


def in_index(
    master_id: str,
    artist: str,
    title: str,
    known_masters: set[str],
    known_titles: set[tuple[str, str]],
) -> bool:
    """True when an album is in the index: by master ID, or by artist and
    title (Discogs sometimes has two masters for one album)."""
    titles = {(_normalise(a), _normalise(t)) for a, t in known_titles}
    return master_id in known_masters or (
        (_normalise(artist), _normalise(title)) in titles
    )


def unknown_masters(
    discogs: DiscogsClient,
    known_masters: set[str],
    known_titles: set[tuple[str, str]],
    count: int,
    seed: int,
    genres: tuple[str, ...] = GENRES,
    pages: int = 20,
) -> list[dict[str, str]]:
    """Up to ``count`` popular vinyl masters that are not in the index, the
    same number from each of ``genres``, taken from random results pages (of
    the first ``pages``)."""
    rng = random.Random(seed)
    known_titles = {(_normalise(a), _normalise(t)) for a, t in known_titles}
    quota = -(-count // len(genres))
    taken = {genre: 0 for genre in genres}
    found: list[dict[str, str]] = []
    seen: set[str] = set()
    plan = [(g, p) for g in genres for p in range(1, pages + 1)]
    rng.shuffle(plan)
    for genre, page in plan:
        if taken[genre] >= quota:
            continue
        query = urlencode(
            {
                "type": "master",
                "format": "Vinyl",
                "genre": genre,
                "sort": "have",
                "sort_order": "desc",
                "per_page": 50,
                "page": page,
            }
        )
        try:
            results = discogs.json(f"/database/search?{query}").get("results") or []
        except (httpx.HTTPError, RuntimeError):
            continue
        for result in results:
            master_id = str(result.get("id") or "")
            artist, title = split_title(str(result.get("title") or ""))
            if (
                not master_id
                or master_id in seen
                or in_index(master_id, artist, title, known_masters, known_titles)
            ):
                continue
            seen.add(master_id)
            found.append(
                {
                    "master_id": master_id,
                    "artist": artist,
                    "title": title,
                    "genre": genre,
                }
            )
            taken[genre] += 1
            if len(found) >= count:
                return found
            if taken[genre] >= quota:
                break
    return found


def _grey_thumb(data: bytes) -> np.ndarray:
    image = ImageOps.exif_transpose(Image.open(io.BytesIO(data)))
    image = image.convert("L").resize((64, 64))
    values = np.asarray(image, np.float32).ravel()
    values -= values.mean()
    norm = float(np.linalg.norm(values))
    return values / norm if norm else values


def same_picture(a: bytes, b: bytes) -> bool:
    """True when two images are the same picture (resized or re-encoded)."""
    return float(_grey_thumb(a) @ _grey_thumb(b)) >= SAME_PICTURE_CORRELATION


def index_masters(
    discogs: DiscogsClient, release_ids: list[str], known: dict[str, str]
) -> dict[str, str]:
    """The master ID of every release, reading from Discogs only the ones
    missing from ``known`` (``""`` when a release has no master)."""
    masters: dict[str, str] = {}
    for release_id in dict.fromkeys(release_ids):
        if known.get(release_id):
            masters[release_id] = known[release_id]
            continue
        try:
            value = discogs.json(f"/releases/{release_id}").get("master_id")
        except (httpx.HTTPError, RuntimeError):
            value = None
        masters[release_id] = str(value) if isinstance(value, int) and value > 0 else ""
    return masters


def known_albums(manifest: dict, master_of: dict[str, str]) -> list[dict[str, str]]:
    """Index entries with a master ID, one per master, in index order."""
    albums: list[dict[str, str]] = []
    seen: set[str] = set()
    for entry in manifest["entries"]:
        release_id = str(entry["release_id"])
        master_id = master_of.get(release_id, "")
        if not master_id or master_id in seen:
            continue
        seen.add(master_id)
        albums.append(
            {
                "release_id": release_id,
                "master_id": master_id,
                "artist": str(entry.get("artist") or ""),
                "title": str(entry.get("title") or ""),
            }
        )
    return albums


class CachedDiscogs:
    """Remembers JSON answers, so the master read by :func:`pick_pressing`
    is not requested again for its reference picture."""

    def __init__(self, discogs: DiscogsClient) -> None:
        self._discogs = discogs
        self._json: dict[str, dict] = {}

    def json(self, path: str) -> dict:
        if path not in self._json:
            self._json[path] = self._discogs.json(path)
        return self._json[path]

    def download(self, url: str) -> bytes:
        return self._discogs.download(url)


def collect(
    discogs: CachedDiscogs,
    albums: list[dict[str, str]],
    kind: str,
    output: Path,
    rows: dict[str, dict[str, str]],
    log,
) -> None:
    """Fetch one picture per album into ``rows`` (keyed ``<kind>-<master>``)."""
    images = output / "images"
    images.mkdir(parents=True, exist_ok=True)
    for number, album in enumerate(albums, start=1):
        key = f"{kind}-{album['master_id']}"
        label = f"[{kind} {number}/{len(albums)}] {album['artist']} - {album['title']}"
        path = images / f"{key}.jpg"
        if key in rows and path.exists():
            continue
        try:
            # The picture the index was built from, and the master's picture
            # today (Discogs can change it after the index was built).
            references = [
                url
                for url in (
                    album.get("cover_url"),
                    primary_image_url(discogs.json(f"/masters/{album['master_id']}")),
                )
                if url
            ]
            avoid = {discogs_file_name(url) for url in references}
            originals = [discogs.download(url) for url in references]
            while True:
                picked = pick_pressing(discogs, album["master_id"], avoid=avoid)
                if picked is None:
                    break
                release_id, url = picked
                data = discogs.download(url)
                if not any(same_picture(data, ref) for ref in originals):
                    break
                avoid.add(discogs_file_name(url))  # the same picture: next one
            if picked is None:
                log(f"skip (no picture unlike the reference): {label}")
                continue
        except (httpx.HTTPError, RuntimeError, OSError) as error:
            log(f"skip ({error}): {label}")
            continue
        temporary = path.with_suffix(".part")
        temporary.write_bytes(data)
        temporary.replace(path)
        rows[key] = {
            "key": key,
            "set": kind,
            # Known albums are scored against the index release; unknown ones
            # keep the pressing the picture came from.
            "release_id": album.get("release_id") or release_id,
            "master_id": album["master_id"],
            "artist": album["artist"],
            "title": album["title"],
            "image_url": url,
            "label": "",
            "genre": album.get("genre", ""),
            "note": "",
        }
        log(f"ok {label}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--index", type=Path, default=Path("data/feature_index_5k"))
    parser.add_argument(
        "--albums", type=Path, default=Path("datasets/reference_albums_5k.csv")
    )
    parser.add_argument("--output", type=Path, default=Path("data/eval_s3_04"))
    parser.add_argument("--csv", type=Path, default=Path("datasets/eval_s3_04.csv"))
    parser.add_argument(
        "--masters",
        type=Path,
        default=Path("datasets/index_masters_5k.csv"),
        help="release_id,master_id of every index entry; filled in when missing",
    )
    parser.add_argument("--known", type=int, default=300)
    parser.add_argument("--unknown", type=int, default=150)
    parser.add_argument("--seed", type=int, default=4)
    parser.add_argument(
        "--known-list",
        type=Path,
        help="CSV with release_id: collect every one of these index albums as "
        "the known set, instead of a random sample",
    )
    parser.add_argument(
        "--exclude",
        type=Path,
        action="append",
        default=[],
        help="earlier picture list whose albums must not be picked as unknown",
    )
    args = parser.parse_args()
    token = os.environ.get("DISCOGS_TOKEN", "").strip()
    if not token:
        parser.error("Set DISCOGS_TOKEN to fetch pictures from Discogs.")

    def log(message: str) -> None:
        print(message, file=sys.stderr, flush=True)

    rows = {row["key"]: row for row in read_csv(args.csv)} if args.csv.is_file() else {}
    manifest = json.loads((args.index / "manifest.json").read_text())
    release_ids = [str(e["release_id"]) for e in manifest["entries"]]
    # Every index entry counts when excluding albums from the unknown set,
    # also the ones without a master ID.
    known_titles = {
        (str(e.get("artist") or ""), str(e.get("title") or ""))
        for e in manifest["entries"]
    }
    try:
        with httpx.Client() as client:
            discogs = CachedDiscogs(DiscogsClient(client, token))
            source = args.masters if args.masters.is_file() else args.albums
            master_of = index_masters(
                discogs,
                release_ids,
                {r["release_id"]: r.get("master_id", "") for r in read_csv(source)},
            )
            write_csv(
                args.masters,
                ("release_id", "master_id"),
                [{"release_id": r, "master_id": m} for r, m in master_of.items()],
            )
            covers = {
                r["release_id"]: r.get("cover_url", "") for r in read_csv(args.albums)
            }
            index_albums = [
                {**album, "cover_url": covers.get(album["release_id"], "")}
                for album in known_albums(manifest, master_of)
            ]
            if args.known_list:
                wanted = {r["release_id"] for r in read_csv(args.known_list)}
                known = [a for a in index_albums if a["release_id"] in wanted]
            else:
                known = random.Random(args.seed).sample(
                    index_albums, min(args.known, len(index_albums))
                )
            known_masters = {m for m in master_of.values() if m}
            for earlier in args.exclude:
                known_masters |= {r["master_id"] for r in read_csv(earlier)}
            collect(discogs, known, "known", args.output, rows, log)
            unknown = unknown_masters(
                discogs, known_masters, known_titles, args.unknown, args.seed
            )
            collect(discogs, unknown, "unknown", args.output, rows, log)
    except KeyboardInterrupt:
        log("stopped: saving what was fetched so far")
    write_csv(args.csv, COLUMNS, sorted(rows.values(), key=lambda r: r["key"]))
    counts = {
        k: sum(r["set"] == k for r in rows.values()) for k in ("known", "unknown")
    }
    print(
        f"{counts['known']} known and {counts['unknown']} unknown pictures "
        f"in {args.csv}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
