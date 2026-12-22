"""Optional listener counts for the playable subset of a release."""

import os

import httpx


def listener_count(value: object) -> int | None:
    """Last.fm returns decimal strings. Do not treat unknown counts as zero."""
    if (
        isinstance(value, str)
        and value.isascii()
        and value.isdecimal()
        and len(value) <= 19
    ):
        value = int(value)
    if type(value) is int and 0 <= value < 2**63:
        return value
    return None


def _key(name: str) -> str:
    return " ".join(name.casefold().split())


def _lastfm_counts(client: httpx.Client, artist: str) -> dict[str, int]:
    """One bounded lookup per release. Ignore unrelated recordings and API errors."""
    api_key = os.getenv("LASTFM_API_KEY", "").strip()
    if not api_key or not artist.strip():
        return {}
    try:
        response = client.get(
            "https://ws.audioscrobbler.com/2.0/",
            params={
                "method": "artist.gettoptracks",
                "artist": artist,
                "limit": 200,
                "format": "json",
                "api_key": api_key,
            },
            headers={
                "User-Agent": "JamSCAN/0.1 (+https://github.com/emrecandir9/JamScan)"
            },
            timeout=2.0,
            follow_redirects=False,
        )
        response.raise_for_status()
        payload = response.json()
    except (httpx.HTTPError, ValueError):
        return {}

    top = payload.get("toptracks") if isinstance(payload, dict) else None
    rows = top.get("track") if isinstance(top, dict) else None
    if not isinstance(rows, list):
        return {}

    counts = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("artist"), dict):
            continue
        name, title = row["artist"].get("name"), row.get("name")
        if not isinstance(name, str) or _key(name) != _key(artist):
            continue
        count = listener_count(row.get("listeners"))
        if isinstance(title, str) and title.strip() and count is not None:
            key = _key(title)
            counts[key] = max(counts.get(key, 0), count)
    return counts


def rank_previews(client: httpx.Client, artist: str, tracks: list[dict]) -> None:
    """Annotate playable tracks without reordering the Discogs tracklist."""
    playable = [track for track in tracks if track["preview_url"]]
    missing = [track for track in playable if track["listener_count"] is None]
    if missing:
        counts = _lastfm_counts(client, artist)
        for track in missing:
            track["listener_count"] = counts.get(_key(track["title"]))

    # Stable sort breaks ties in tracklist order. Unknowns stay unranked.
    known = [track for track in playable if track["listener_count"] is not None]
    known.sort(key=lambda track: track["listener_count"], reverse=True)
    for rank, track in enumerate(known, start=1):
        track["popularity_rank"] = rank
