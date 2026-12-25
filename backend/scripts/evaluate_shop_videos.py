"""Score ``POST /scans`` recognition on the S3-03 record-shop videos.

``datasets/shop_visits.csv`` lists the 23 cover visits: the clip, the time the
cover is in view, and its release. A visit is found when the album is accepted
in at least one frame of that time. Accepting an album that is not in view is
a wrong result.

Eight of the albums are not in the released index; their covers are in
``datasets/shop_references.csv`` and must be appended first (docs/S4-05.md).
The videos and frames are not in git::

    python -m scripts.extract_video_frames ~/Downloads/IMG_6445.MOV \\
        --output ../mobile/build/video_frames
    python -m scripts.evaluate_shop_videos --frames ../mobile/build/video_frames \\
        --index data/feature_index_5k_shop \\
        --siglip models/siglip-base-patch16-224.onnx > report.json
"""

import argparse
import dataclasses
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from app.recognition.embedder import OnnxSiglipEmbedder
from app.recognition.feature_index import FeatureIndex
from app.recognition.frame_recognizer import FrameRecognizer, FrameSettings
from scripts.evaluate_frames import prepare
from scripts.fetch_master_covers import read_csv

WORKERS = 3


@dataclasses.dataclass(frozen=True)
class Frame:
    clip: str
    ms: int
    accepted: tuple[str, ...]


def score_visits(frames: list[Frame], visits: list[dict[str, str]]) -> dict:
    """Frames in which each visit was found, and accepted albums not in view."""

    def in_view(visit: dict[str, str], frame: Frame) -> bool:
        start, end = int(visit["start_ms"]), int(visit["end_ms"])
        return visit["clip"] == frame.clip and start <= frame.ms <= end

    found = [
        {
            **visit,
            "frames_found": sum(
                in_view(visit, f) and visit["release_id"] in f.accepted for f in frames
            ),
        }
        for visit in visits
    ]
    wrong = [
        {"clip": f.clip, "ms": f.ms, "release_id": release_id}
        for f in frames
        for release_id in f.accepted
        if not any(in_view(v, f) and v["release_id"] == release_id for v in visits)
    ]
    return {
        "visits": len(visits),
        "found": sum(v["frames_found"] > 0 for v in found),
        "wrong": wrong,
        "per_visit": found,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--frames", type=Path, required=True)
    parser.add_argument("--visits", type=Path, default=Path("datasets/shop_visits.csv"))
    parser.add_argument(
        "--index", type=Path, default=Path("data/feature_index_5k_shop")
    )
    parser.add_argument("--siglip", type=Path, required=True)
    parser.add_argument("--strong-inliers", type=int, nargs="+", default=[40, 80])
    parser.add_argument("--step-ms", type=int, default=200)
    args = parser.parse_args()

    visits = read_csv(args.visits)
    paths = [
        path
        for clip in sorted({v["clip"] for v in visits})
        for path in sorted((args.frames / clip).glob("*.jpg"))
        if int(path.stem) % args.step_ms == 0
    ]
    index = FeatureIndex.load(args.index)
    embedder = OnnxSiglipEmbedder(args.siglip)
    report = {"index_covers": len(index), "frames": len(paths), "strong_inliers": {}}
    with ThreadPoolExecutor(WORKERS) as pool:
        for value in args.strong_inliers:
            settings = dataclasses.replace(FrameSettings(), strong_inliers=value)
            recognizer = FrameRecognizer(index, embedder, settings)

            def scan(path: Path, recognizer=recognizer) -> Frame:
                covers = recognizer.recognize(prepare(path.read_bytes())).covers
                accepted = tuple(c.entry.release_id for c in covers)
                return Frame(path.parent.name, int(path.stem), accepted)

            frames = list(pool.map(scan, paths))
            report["strong_inliers"][str(value)] = score_visits(frames, visits)
    print(json.dumps(report, indent=1, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
