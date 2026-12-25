"""Score whole-frame recognition (``POST /scans``) on a labelled photo set.

Each photo goes through the same steps as an upload to ``/scans``: decoded
upright, scaled so its longer side is at most 960 px (what the app sends),
then :meth:`FrameRecognizer.recognize`.

- **Top-1**: the true album is among the accepted covers.
- **Top-5**: it is among the first five retrieval candidates.
- **Wrong match**: an accepted cover that is not the true album. A photo can
  show other records, so each one is listed for a check by eye.
- **Rejected**: nothing accepted (the right outcome for unknown albums).
- **Latency**: wall time of ``recognize`` on this machine.

An album counts as the same when the release IDs match or, for index entries
of another pressing, when the master IDs match.

The photo list is the CSV written by ``scripts.collect_eval_photos``, with the
``label`` column filled in by eye (``photo``, ``scan`` or ``reject``).
Rejected and unlabelled rows are left out. A threshold sweep re-runs the set
with other ``FrameSettings``. The report is JSON, saved as evidence::

    python -m scripts.evaluate_frames --photos datasets/eval_s3_04.csv \\
        --images data/eval_s3_04/images --index data/feature_index_5k \\
        --siglip models/siglip-base-patch16-224.onnx > report.json
"""

import argparse
import dataclasses
import json
import statistics
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from time import perf_counter

import cv2
import numpy as np
from PIL import Image

from app.recognition.feature_index import FeatureIndex
from app.recognition.frame_recognizer import (
    AppearanceEmbedder,
    FrameRecognizer,
    FrameSettings,
)
from app.recognition.local_features import frame_features
from app.recognition.preprocess import load_image
from scripts.fetch_master_covers import read_csv

UPLOAD_SIDE = 960
LABELS = ("photo", "scan")
OTHER_EDITION = "other edition art"
STAGES = ("features", "retrieval", "verify", "appearance")
SWEEP_WORKERS = 3
SWEEP_GRID = (
    [{"min_inliers": n} for n in (10, 12, 15, 20, 25)]
    + [{"fallback_min_score": s} for s in (0.74, 0.82)]
    # Matches with this many inliers skip the coverage check.
    + [{"strong_inliers": n} for n in (40, 80, 150, 10**6)]
)


@dataclass(frozen=True)
class Truth:
    release_id: str
    master_id: str
    set: str  # "known" or "unknown"
    label: str = ""
    genre: str = ""
    note: str = ""

    @property
    def group(self) -> str:
        return f"{self.set}/{self.label}" if self.label else self.set


def prepare(data: bytes, side: int = UPLOAD_SIDE) -> Image.Image:
    """Decode like ``/scans`` and shrink to the size the app uploads."""
    image = load_image(data)
    scale = side / max(image.size)
    if scale < 1:
        size = (round(image.width * scale), round(image.height * scale))
        image = image.resize(size, Image.Resampling.LANCZOS)
    return image


def _same_album(release_id: str, truth: Truth, masters: dict[str, str]) -> bool:
    if truth.set != "known":
        return False
    if release_id == truth.release_id:
        return True
    return bool(truth.master_id) and masters.get(release_id) == truth.master_id


def ranked_albums(accepted: list[str], candidates: list[str]) -> list[str]:
    """Releases in answer order: the accepted covers, then the retrieval
    candidates, each release once (an index can hold several photos of one
    release)."""
    return list(dict.fromkeys([*accepted, *candidates]))


def score(
    recognizer: FrameRecognizer,
    index: FeatureIndex,
    image: Image.Image,
    truth: Truth,
    masters: dict[str, str],
) -> dict:
    """One photo's outcome."""
    started = perf_counter()
    result = recognizer.recognize(image)
    total_ms = (perf_counter() - started) * 1000
    accepted = [c.entry.release_id for c in result.covers]
    frame, _scale = frame_features(np.asarray(image.convert("L")))
    candidates = [
        index.entries[row].release_id
        for row, _ in index.candidates(frame.descriptors, 10)
    ]
    top5 = ranked_albums(accepted, candidates)[:5]
    area = float(image.width * image.height)
    return {
        "top1": any(_same_album(r, truth, masters) for r in accepted),
        "top5": any(_same_album(r, truth, masters) for r in top5),
        "accepted": accepted,
        "methods": [c.method for c in result.covers],
        # Inliers (geometry) or cosine (appearance), and outline size as a
        # share of the picture.
        "scores": [round(float(c.score), 3) for c in result.covers],
        "areas": [
            round(abs(cv2.contourArea(np.float32(c.quad))) / area, 3)
            for c in result.covers
        ],
        "wrong": [r for r in accepted if not _same_album(r, truth, masters)],
        "rejected": not accepted,
        "total_ms": round(total_ms, 1),
        "timings_ms": {k: round(v, 1) for k, v in result.timings_ms.items()},
    }


def summarise(rows: list[dict]) -> dict:
    n = len(rows)
    if n == 0:
        return {"n": 0}
    times = [r["total_ms"] for r in rows]
    return {
        "n": n,
        "top1": round(sum(r["top1"] for r in rows) / n, 4),
        "top5": round(sum(r["top5"] for r in rows) / n, 4),
        "false_match_photos": sum(bool(r["wrong"]) for r in rows),
        "rejected": round(sum(r["rejected"] for r in rows) / n, 4),
        "latency_ms": {
            "median": round(statistics.median(times), 1),
            "p90": round(float(np.percentile(times, 90)), 1),
        },
    }


def _spread(values: list[float]) -> dict[str, float]:
    return {
        "median": round(statistics.median(values), 1),
        "p90": round(float(np.percentile(values, 90)), 1),
    }


def latency(rows: list[dict]) -> dict[str, dict[str, float]]:
    """Median and 90th percentile of each stage and of the total."""
    found = {
        stage: _spread([r["timings_ms"].get(stage, 0.0) for r in rows])
        for stage in STAGES
        if any(stage in r["timings_ms"] for r in rows)
    }
    found["total"] = _spread([r["total_ms"] for r in rows])
    return found


def by_group(
    rows: list[dict], truths: list[Truth], skip_note: str | None = None
) -> dict[str, dict]:
    """Summaries per set and label, leaving out rows with ``skip_note``."""
    groups: dict[str, list[dict]] = {}
    for row, truth in zip(rows, truths, strict=True):
        if skip_note is None or truth.note != skip_note:
            groups.setdefault(truth.group, []).append(row)
    return {group: summarise(items) for group, items in sorted(groups.items())}


def sweep(
    index: FeatureIndex,
    appearance: AppearanceEmbedder | None,
    images: list[Image.Image],
    truths: list[Truth],
    masters: dict[str, str],
    grid=SWEEP_GRID,
) -> list[dict]:
    """The set's results under each change to the default ``FrameSettings``.
    Pictures run in parallel, so the times in these results are not comparable
    with the main run."""
    results = []
    for change in grid:
        settings = dataclasses.replace(FrameSettings(), **change)
        recognizer = FrameRecognizer(index, appearance, settings)

        def one(image, truth, recognizer=recognizer):
            return score(recognizer, index, image, truth, masters)

        with ThreadPoolExecutor(SWEEP_WORKERS) as pool:
            rows = list(pool.map(one, images, truths))
        results.append({"settings": change, "sets": by_group(rows, truths)})
    return results


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--photos", type=Path, default=Path("datasets/eval_s3_04.csv"))
    parser.add_argument("--images", type=Path, default=Path("data/eval_s3_04/images"))
    parser.add_argument("--index", type=Path, default=Path("data/feature_index_5k"))
    parser.add_argument(
        "--albums", type=Path, default=Path("datasets/reference_albums_5k.csv")
    )
    parser.add_argument(
        "--masters",
        type=Path,
        default=Path("datasets/index_masters_5k.csv"),
        help="release_id,master_id of every index entry (scripts.collect_eval_photos)",
    )
    parser.add_argument("--siglip", type=Path, default=None)
    parser.add_argument("--no-sweep", action="store_true")
    parser.add_argument(
        "--sweep-only", metavar="SETTING", help="sweep only this FrameSettings value"
    )
    args = parser.parse_args()

    def log(message: str) -> None:
        print(message, file=sys.stderr, flush=True)

    index = FeatureIndex.load(args.index)
    appearance = None
    if args.siglip is not None and index.siglip is not None:
        from app.recognition.embedder import OnnxSiglipEmbedder

        appearance = OnnxSiglipEmbedder(args.siglip)
    masters = {
        row["release_id"]: row.get("master_id", "")
        for source in (args.albums, args.masters)
        if source.is_file()
        for row in read_csv(source)
        if row.get("release_id") and row.get("master_id")
    }
    photos = read_csv(args.photos)
    used = [p for p in photos if p.get("label") in LABELS]
    log(f"{len(used)} of {len(photos)} photos labelled photo or scan")
    images = [prepare((args.images / f"{p['key']}.jpg").read_bytes()) for p in used]
    truths = [
        Truth(
            p["release_id"],
            p["master_id"],
            p["set"],
            p["label"],
            p.get("genre", ""),
            p.get("note", ""),
        )
        for p in used
    ]

    names = {e.release_id: f"{e.artist} - {e.title}" for e in index.entries}
    recognizer = FrameRecognizer(index, appearance)
    rows = []
    for number, (photo, image, truth) in enumerate(zip(used, images, truths), 1):
        row = score(recognizer, index, image, truth, masters)
        rows.append({"key": photo["key"], "group": truth.group, **row})
        if number % 25 == 0:
            log(f"scored {number}/{len(used)}")

    report = {
        "index": {"path": str(args.index), "covers": len(index)},
        "appearance_fallback": appearance is not None,
        "settings": dataclasses.asdict(FrameSettings()),
        "photos": {
            "total": len(photos),
            "used": len(used),
            "labels": {
                label: sum(p.get("label") == label for p in photos)
                for label in (*LABELS, "reject", "")
            },
        },
        "sets": by_group(rows, truths),
        # Without known albums whose picture shows another edition's art.
        "adjusted": by_group(rows, truths, skip_note=OTHER_EDITION),
        "notes": {
            note: sum(p.get("note") == note for p in used)
            for note in sorted({p.get("note", "") for p in used} - {""})
        },
        "unknown_by_genre": by_group(
            [r for r, t in zip(rows, truths, strict=True) if t.set == "unknown"],
            [
                dataclasses.replace(t, label=t.genre or "?")
                for t in truths
                if t.set == "unknown"
            ],
        ),
        "latency_ms": latency(rows),
        "wrong": [
            {
                "key": photo["key"],
                "truth": f"{photo['artist']} - {photo['title']}",
                "matched": [names.get(r, r) for r in row["wrong"]],
                "methods": row["methods"],
                "scores": row["scores"],
                "areas": row["areas"],
            }
            for photo, row in zip(used, rows, strict=True)
            if row["wrong"]
        ],
        "rows": rows,
    }
    if not args.no_sweep:
        log("threshold sweep")
        grid = [c for c in SWEEP_GRID if args.sweep_only in (None, *c)]
        report["sweep"] = sweep(index, appearance, images, truths, masters, grid)
    print(json.dumps(report, indent=1))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
