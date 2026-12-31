"""Fetch genres, styles, year and cover of every catalogue album (S4-02).

The album list (``datasets/reference_albums_5k.csv``) has at most one broad
genre per album and no styles, which is too little to recommend albums. For
each album this reads its Discogs master (the album across all pressings),
or the release when it has no master, and writes::

    datasets/catalogue_metadata_5k.csv
        release_id,master_id,artist,title,year,genres,styles,cover_url

``genres`` and ``styles`` are separated by ``;``. One API request per album,
at the Discogs limit of 60 per minute: about 90 minutes for 5,000 albums.
Albums already in the output are skipped, so a stopped run (Ctrl+C) is
resumed by starting it again. Some masters list no styles; afterwards those
albums are read again from their release, and the release's genres and
styles are added (one more request each).

    python -m scripts.fetch_catalogue_metadata

Requires ``DISCOGS_TOKEN`` in the environment.
"""

import argparse
import csv
import os
import sys
from collections.abc import Callable
from pathlib import Path

import httpx

from scripts.fetch_master_covers import DiscogsClient, primary_image_url, read_csv

COLUMNS = (
    "release_id",
    "master_id",
    "artist",
    "title",
    "year",
    "genres",
    "styles",
    "cover_url",
)


def _names(values: object) -> list[str]:
    if not isinstance(values, list):
        return []
    return [v.strip() for v in values if isinstance(v, str) and v.strip()]


def metadata_row(discogs: DiscogsClient, album: dict[str, str]) -> dict[str, str]:
    """One output row for ``album`` (a row of the album list)."""
    release_id = album["release_id"]
    master_id = (album.get("master_id") or "").strip()
    data: dict | None = None
    if master_id:
        try:
            data = discogs.json(f"/masters/{master_id}")
        except httpx.HTTPStatusError as error:
            if error.response.status_code != 404:
                raise
    if data is None:
        data = discogs.json(f"/releases/{release_id}")
        value = data.get("master_id")
        master_id = str(value) if isinstance(value, int) and value > 0 else ""
    year = data.get("year")
    return {
        "release_id": release_id,
        "master_id": master_id,
        "artist": album["artist"],
        "title": album["title"],
        "year": str(year)
        if isinstance(year, int) and year > 0
        else album.get("year", ""),
        "genres": ";".join(_names(data.get("genres"))),
        "styles": ";".join(_names(data.get("styles"))),
        "cover_url": primary_image_url(data) or album.get("cover_url", ""),
    }


def fetch_all(
    discogs: DiscogsClient,
    albums: list[dict[str, str]],
    output: Path,
    log: Callable[[str], None] = print,
) -> tuple[int, int]:
    """Append a row per album not yet in ``output``; return (added, failed)."""
    done = {r["release_id"] for r in read_csv(output)} if output.is_file() else set()
    new_file = not output.is_file()
    added = failed = 0
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("a", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=COLUMNS, lineterminator="\n")
        if new_file:
            writer.writeheader()
        try:
            for number, album in enumerate(albums, start=1):
                if not album.get("release_id") or album["release_id"] in done:
                    continue
                label = f"{album['artist']} - {album['title']}"
                try:
                    row = metadata_row(discogs, album)
                except (httpx.HTTPError, RuntimeError) as error:
                    failed += 1
                    log(f"skip ({error}): {label}")
                    continue
                writer.writerow(row)
                file.flush()  # A stopped run keeps every finished row.
                done.add(album["release_id"])
                added += 1
                if added % 100 == 0:
                    log(f"[{number}/{len(albums)}] {added} added")
        except KeyboardInterrupt:
            log("stopped: run again to continue")
    return added, failed


def fill_gaps(
    discogs: DiscogsClient, output: Path, log: Callable[[str], None] = print
) -> int:
    """Add the release's genres and styles to rows without styles; return
    how many rows gained styles. The file is rewritten in place."""
    rows = read_csv(output)
    filled = 0
    try:
        for row in rows:
            if row["styles"]:
                continue
            try:
                release = discogs.json(f"/releases/{row['release_id']}")
            except (httpx.HTTPError, RuntimeError) as error:
                log(f"no release ({error}): {row['artist']} - {row['title']}")
                continue
            styles = sorted(set(_names(release.get("styles"))))
            genres = set(row["genres"].split(";")) - {""}
            row["genres"] = ";".join(
                sorted(genres | set(_names(release.get("genres"))))
            )
            if styles:
                row["styles"] = ";".join(styles)
                filled += 1
    except KeyboardInterrupt:
        log("stopped: saving the rows filled so far")
    temporary = output.with_suffix(".part")
    with temporary.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=COLUMNS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    temporary.replace(output)
    return filled


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument(
        "--albums", type=Path, default=Path("datasets/reference_albums_5k.csv")
    )
    parser.add_argument(
        "--output", type=Path, default=Path("datasets/catalogue_metadata_5k.csv")
    )
    parser.add_argument("--limit", type=int, default=None, help="first N albums only")
    args = parser.parse_args(argv)
    token = os.environ.get("DISCOGS_TOKEN", "").strip()
    if not token:
        parser.error("Set DISCOGS_TOKEN to fetch metadata from Discogs.")
    albums = read_csv(args.albums)[: args.limit]
    with httpx.Client() as client:
        discogs = DiscogsClient(client, token)
        added, failed = fetch_all(
            discogs, albums, args.output, log=lambda m: print(m, file=sys.stderr)
        )
        filled = fill_gaps(
            discogs, args.output, log=lambda m: print(m, file=sys.stderr)
        )
    total = len(read_csv(args.output))
    print(
        f"{added} albums added, {failed} failed, {filled} gained styles from "
        f"their release, {total} in {args.output} "
        f"({discogs.api_requests} Discogs API requests)"
        + ("; run again to retry the failed ones" if failed else "")
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
