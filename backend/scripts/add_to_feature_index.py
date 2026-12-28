"""Add covers to an existing feature index without rebuilding it (S3-06).

Copies ``--index`` to ``--output`` with new covers appended. Only the new
covers are described (RootSIFT, plus SigLIP when the index has embeddings);
the source index is never changed. Point the server at the result with
``JAMSCAN_FEATURE_INDEX_DIR`` and restart it.

Covers come from dataset folders (``covers.csv`` + images, as written by
``scripts.fetch_master_covers`` or queued by ``POST /catalogue/additions``),
or are fetched first from an album list (``scripts.build_album_list``)::

    # Covers verified after failed scans
    python -m scripts.add_to_feature_index --dataset data/catalogue_additions

    # 100 albums beyond the 5,000 (needs DISCOGS_TOKEN)
    python -m scripts.build_album_list --include datasets/reference_albums_5k.csv \\
        --target 5100 --output datasets/reference_albums_extra.csv
    python -m scripts.add_to_feature_index \\
        --albums datasets/reference_albums_extra.csv --limit 100

Albums already in the index (same release, or same master when the index's
``sources.csv`` is known) are skipped. Covers that are too small or have too
few keypoints are left out and listed in ``<output>/rejected.csv``; wide
images are added but listed in ``<output>/added.csv`` for review.
"""

import argparse
import csv
import json
import os
import sys
import time
from pathlib import Path

import httpx

from app.recognition.catalogue import (
    RawIndex,
    describe_datasets,
    folder_size_mb,
    peak_memory_mb,
    read_rows,
)
from app.recognition.config import DEFAULT_SIGLIP_PATH, LARGE_FEATURE_INDEX_DIR
from app.recognition.embedder import OnnxSiglipEmbedder
from app.recognition.feature_index import FeatureIndex
from scripts.fetch_master_covers import (
    COVER_COLUMNS,
    SOURCE_COLUMNS,
    DiscogsClient,
    fetch_all,
    write_csv,
)

DEFAULT_SOURCES = Path("data/reference_5k_master/sources.csv")


def fetch_albums(
    albums: Path,
    covers: Path,
    limit: int,
    known_releases: set[str],
    known_masters: set[str],
) -> Path:
    """Download covers for up to ``limit`` albums of ``albums`` that are not
    known yet; returns the dataset folder."""
    token = os.environ.get("DISCOGS_TOKEN", "").strip()
    if not token:
        raise SystemExit("Set DISCOGS_TOKEN to fetch covers from Discogs.")
    rows = [
        row
        for row in read_rows(albums)
        if row.get("release_id")
        and row["release_id"] not in known_releases
        and (row.get("master_id") or "") not in known_masters
    ][:limit]
    started = time.perf_counter()
    with httpx.Client() as client:
        discogs = DiscogsClient(client, token)
        cover_rows, sources, failed = fetch_all(
            discogs,
            rows,
            {r["release_id"]: r.get("master_id", "") for r in rows},
            covers,
            log=lambda message: print(message, file=sys.stderr),
        )
    write_csv(covers / "covers.csv", COVER_COLUMNS, cover_rows)
    write_csv(covers / "sources.csv", SOURCE_COLUMNS, sources)
    minutes = (time.perf_counter() - started) / 60
    print(
        f"Fetched {len(cover_rows)} covers ({failed} failed) in {minutes:.1f} min, "
        f"{discogs.api_requests} Discogs API requests"
    )
    return covers


def _write(path: Path, rows: list[dict], columns: tuple[str, ...]) -> None:
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=columns, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--index", type=Path, default=LARGE_FEATURE_INDEX_DIR)
    parser.add_argument(
        "--output", type=Path, default=Path("data/feature_index_5k_plus")
    )
    parser.add_argument("--dataset", type=Path, action="append", default=[])
    parser.add_argument("--albums", type=Path, help="album list to fetch covers for")
    parser.add_argument("--covers", type=Path, default=Path("data/reference_extra"))
    parser.add_argument("--limit", type=int, default=100)
    parser.add_argument(
        "--sources",
        type=Path,
        action="append",
        help="sources.csv of the index's covers, to skip known masters "
        f"(default {DEFAULT_SOURCES} when present)",
    )
    parser.add_argument("--siglip", type=Path, default=DEFAULT_SIGLIP_PATH)
    parser.add_argument(
        "--check-load", action="store_true", help="load the result and time it"
    )
    args = parser.parse_args(argv)
    if args.output.resolve() == args.index.resolve():
        parser.error("--output must be a new folder: the source index stays as it is.")
    if not args.dataset and not args.albums:
        parser.error("Give --dataset and/or --albums.")

    started = time.perf_counter()
    raw = RawIndex.load(args.index)
    load_seconds = time.perf_counter() - started
    before = len(raw.entries)
    known_releases = raw.release_ids()
    sources = args.sources or ([DEFAULT_SOURCES] if DEFAULT_SOURCES.is_file() else [])
    known_masters = {
        r["master_id"] for s in sources for r in read_rows(s) if r.get("master_id")
    }

    siglip = None
    if raw.siglip is not None:
        if not args.siglip.is_file():
            parser.error(f"The index has SigLIP embeddings: {args.siglip} is needed.")
        siglip = OnnxSiglipEmbedder(args.siglip)

    datasets = list(args.dataset)
    if args.albums:
        datasets.append(
            fetch_albums(
                args.albums, args.covers, args.limit, known_releases, known_masters
            )
        )

    started = time.perf_counter()
    found = describe_datasets(
        datasets,
        known_releases,
        known_masters,
        siglip.embed if siglip is not None else None,
        log=lambda message: print(message, file=sys.stderr),
    )
    entries, features, embeddings = found.entries, found.features, found.embeddings
    added, rejected = found.added, found.rejected
    describe_seconds = time.perf_counter() - started
    raw.append(entries, features, embeddings if siglip is not None else None)

    started = time.perf_counter()
    raw.save(args.output)
    save_seconds = time.perf_counter() - started
    _write(
        args.output / "added.csv",
        added,
        ("release_id", "artist", "title", "keypoints", "warnings"),
    )
    _write(args.output / "rejected.csv", rejected, ("release_id", "reason"))

    report = {
        "source_index": args.index.as_posix(),
        "covers_before": before,
        "covers_added": len(entries),
        "covers_rejected": len(rejected),
        "flagged_for_review": sum(1 for a in added if a["warnings"]),
        "read_index_s": round(load_seconds, 1),
        "describe_s": round(describe_seconds, 1),
        "describe_s_per_cover": round(describe_seconds / max(1, len(entries)), 2),
        "save_s": round(save_seconds, 1),
        "size_before_mb": round(folder_size_mb(args.index), 1),
        "size_after_mb": round(folder_size_mb(args.output), 1),
        "peak_memory_mb": _round(peak_memory_mb()),
    }
    if args.check_load:
        started = time.perf_counter()
        index = FeatureIndex.load(args.output)
        report["server_load_s"] = round(time.perf_counter() - started, 1)
        report["server_load_peak_memory_mb"] = _round(peak_memory_mb())
        del index
    (args.output / "added_report.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8"
    )
    for key, value in report.items():
        print(f"{key:28} {value}")
    print(
        f"\n{before} + {len(entries)} covers in {args.output}. Use it with "
        f"JAMSCAN_FEATURE_INDEX_DIR={args.output.as_posix()} and restart the server."
    )
    return 0


def _round(value: float | None) -> float | None:
    return None if value is None else round(value)


if __name__ == "__main__":
    raise SystemExit(main())
