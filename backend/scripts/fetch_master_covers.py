"""Download clean master covers for an existing reference dataset.

A Discogs *release* (one pressing) often has a user photo as its first image:
a record on a table, with the sleeve and other objects around it. The
*master* (the album across all pressings) usually has a clean front cover as
its ``primary`` image. Cleaner references match camera crops better.

For every album in ``<reference>/covers.csv`` the master ID is taken from the
album list (``--albums``, as written by ``scripts.build_album_list``); when it
is missing, the release is read to find it. The master's primary image is
downloaded; without a master, the release's own primary image is used.

Output, in a new dataset folder so the current one stays untouched::

    <output>/images/<release_id>.jpg
    <output>/covers.csv     same format as the reference, for build_index
    <output>/sources.csv    where each image came from, for the review page

Images already on disk are not downloaded again, and both CSV files are
written even after Ctrl+C, so a long run is resumed by starting it again.
Review the result with ``scripts.review_covers`` before building an index.

Example::

    python -m scripts.fetch_master_covers --albums datasets/reference_albums_5k.csv \\
        --reference data/reference_5k --output data/reference_5k_master

Requires ``DISCOGS_TOKEN`` in the environment.
"""

import argparse
import csv
import os
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

import httpx

from scripts.api_checks import USER_AGENT
from scripts.discogs import DISCOGS_URL

# Authenticated Discogs API requests are limited to 60 per minute. Image
# downloads come from i.discogs.com and are not counted, so they are not slowed.
REQUEST_INTERVAL_SECONDS = 1.1
MAX_RETRIES = 5
COVER_COLUMNS = ("release_id", "artist", "title", "year", "image")
SOURCE_COLUMNS = ("release_id", "master_id", "source", "image_url")


def primary_image_url(data: dict) -> str | None:
    """The ``primary`` image of a release or master, else its first image."""
    images = [
        image
        for image in data.get("images") or []
        if isinstance(image, dict)
        and isinstance(image.get("uri"), str)
        and image["uri"].startswith("https://")
    ]
    primary = [image for image in images if image.get("type") == "primary"]
    for image in primary or images:
        return image["uri"]
    return None


class DiscogsClient:
    def __init__(
        self,
        client: httpx.Client,
        token: str,
        sleep: Callable[[float], None] = time.sleep,
        interval: float = REQUEST_INTERVAL_SECONDS,
    ) -> None:
        self._client = client
        self._headers = {
            "Authorization": f"Discogs token={token}",
            "User-Agent": USER_AGENT,
        }
        self._sleep = sleep
        self._interval = interval
        self._last_api_request = 0.0
        self.api_requests = 0

    def _get(self, url: str) -> httpx.Response:
        is_api = urlsplit(url).hostname == urlsplit(DISCOGS_URL).hostname
        for attempt in range(MAX_RETRIES):
            if is_api:
                wait = self._last_api_request + self._interval - time.monotonic()
                if wait > 0:
                    self._sleep(wait)
                self._last_api_request = time.monotonic()
                self.api_requests += 1
            try:
                response = self._client.get(url, headers=self._headers, timeout=30)
            except httpx.TransportError:
                self._sleep(2**attempt)
                continue
            if response.status_code == 429:
                self._sleep(60)  # Rate limited: wait for the window to reset.
                continue
            if response.status_code >= 500:
                self._sleep(2**attempt)
                continue
            response.raise_for_status()
            return response
        raise RuntimeError(f"Discogs kept failing for {url}")

    def json(self, path: str) -> dict:
        return self._get(f"{DISCOGS_URL}{path}").json()

    def download(self, url: str) -> bytes:
        return self._get(url).content


@dataclass
class Fetched:
    master_id: str
    source: str  # "master" or "release"
    image_url: str


def find_cover(discogs: DiscogsClient, release_id: str, master_id: str) -> Fetched:
    """Locate the best cover image for one album, preferring the master."""
    release: dict | None = None
    if not master_id:
        release = discogs.json(f"/releases/{release_id}")
        value = release.get("master_id")
        master_id = str(value) if isinstance(value, int) and value > 0 else ""
    if master_id:
        try:
            url = primary_image_url(discogs.json(f"/masters/{master_id}"))
        except httpx.HTTPStatusError as error:
            if error.response.status_code != 404:
                raise
            url = None
        if url:
            return Fetched(master_id, "master", url)
    if release is None:
        release = discogs.json(f"/releases/{release_id}")
    url = primary_image_url(release)
    if not url:
        raise LookupError("no image on the master or the release")
    return Fetched(master_id, "release", url)


def read_csv(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as file:
        return [
            {key: (value or "").strip() for key, value in row.items()}
            for row in csv.DictReader(file)
        ]


def write_csv(path: Path, columns: tuple[str, ...], rows: list[dict]) -> None:
    temporary = path.with_suffix(".part")
    with temporary.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(
            file, fieldnames=columns, lineterminator="\n", extrasaction="ignore"
        )
        writer.writeheader()
        writer.writerows(rows)
    temporary.replace(path)


def fetch_all(
    discogs: DiscogsClient,
    reference: list[dict[str, str]],
    master_ids: dict[str, str],
    output: Path,
    log: Callable[[str], None] = print,
) -> tuple[list[dict[str, str]], list[dict[str, str]], int]:
    """Fetch every album's cover; return covers rows, source rows, failures."""
    images_dir = output / "images"
    images_dir.mkdir(parents=True, exist_ok=True)
    previous = (
        {row["release_id"]: row for row in read_csv(output / "sources.csv")}
        if (output / "sources.csv").is_file()
        else {}
    )
    covers: list[dict[str, str]] = []
    sources: list[dict[str, str]] = []
    failed = 0
    seen: set[str] = set()
    try:
        for number, album in enumerate(reference, start=1):
            release_id = album["release_id"]
            if release_id in seen:
                continue  # One master cover per release is enough.
            seen.add(release_id)
            label = f"{album['artist']} - {album['title']}"
            image_path = images_dir / f"{release_id}.jpg"
            known = previous.get(release_id)
            try:
                if image_path.exists() and known:
                    fetched = Fetched(
                        known["master_id"], known["source"], known["image_url"]
                    )
                else:
                    fetched = find_cover(
                        discogs, release_id, master_ids.get(release_id, "")
                    )
                    data = discogs.download(fetched.image_url)
                    temporary = image_path.with_suffix(".part")
                    temporary.write_bytes(data)
                    temporary.replace(image_path)
            except (httpx.HTTPError, RuntimeError, LookupError, OSError) as error:
                failed += 1
                log(f"skip ({error}): {label}")
                continue
            covers.append(
                {
                    "release_id": release_id,
                    "artist": album["artist"],
                    "title": album["title"],
                    "year": album.get("year", ""),
                    "image": f"images/{release_id}.jpg",
                }
            )
            sources.append({"release_id": release_id, **vars(fetched)})
            log(f"ok {fetched.source:7} [{number}/{len(reference)}]: {label}")
    except KeyboardInterrupt:
        log("stopped: saving what was fetched so far")
    return covers, sources, failed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument(
        "--albums", type=Path, default=Path("datasets/reference_albums_5k.csv")
    )
    parser.add_argument("--reference", type=Path, default=Path("data/reference_5k"))
    parser.add_argument("--output", type=Path, default=Path("data/reference_5k_master"))
    args = parser.parse_args()
    token = os.environ.get("DISCOGS_TOKEN", "").strip()
    if not token:
        parser.error("Set DISCOGS_TOKEN to fetch covers from Discogs.")
    if args.output.resolve() == args.reference.resolve():
        parser.error("--output must be a different folder from --reference.")

    master_ids = {
        row["release_id"]: row.get("master_id", "")
        for row in read_csv(args.albums)
        if row.get("release_id")
    }
    reference = read_csv(args.reference / "covers.csv")
    with httpx.Client() as client:
        discogs = DiscogsClient(client, token)
        covers, sources, failed = fetch_all(
            discogs,
            reference,
            master_ids,
            args.output,
            log=lambda message: print(message, file=sys.stderr),
        )
    write_csv(args.output / "covers.csv", COVER_COLUMNS, covers)
    write_csv(args.output / "sources.csv", SOURCE_COLUMNS, sources)
    from_master = sum(1 for row in sources if row["source"] == "master")
    print(
        f"{len(covers)} covers saved to {args.output} "
        f"({from_master} from masters, {len(covers) - from_master} from releases"
        + (f", {failed} failed: run again to retry" if failed else "")
        + f"; {discogs.api_requests} API requests)"
    )
    return 0 if covers else 1


if __name__ == "__main__":
    raise SystemExit(main())
