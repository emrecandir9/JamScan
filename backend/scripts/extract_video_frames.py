"""Extract upright colour frames from videos for the video import replay test.

Each video becomes ``<output>/<stem>/<ms>.jpg``: a JPEG every ``--step-ms``
milliseconds, at most ``--max-side`` pixels on its longer side (960, as the
app sends to ``POST /scans``), turned upright from the video's rotation
metadata, plus ``duration_ms.txt``. ``mobile/test/state/video_import_replay_test.dart``
reads them in place of the phone's native frame reader.

The videos and frames are not committed. Run from ``backend``::

    uv run python scripts/extract_video_frames.py ~/Downloads/IMG_6445.MOV \\
        --output ../mobile/build/video_frames
"""

from __future__ import annotations

import argparse
from pathlib import Path

import cv2


def extract(video: Path, out_dir: Path, step_ms: int, max_side: int) -> int:
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("*.jpg"):
        old.unlink()
    capture = cv2.VideoCapture(str(video))
    # Honour the rotation stored in phone videos (on by default in recent
    # OpenCV builds, set explicitly so older ones agree).
    capture.set(cv2.CAP_PROP_ORIENTATION_AUTO, 1)
    if not capture.isOpened():
        raise SystemExit(f"Cannot open {video}")
    next_ms = 0
    written = 0
    last_ms = 0
    while True:
        ok, frame = capture.read()
        if not ok:
            break
        ms = int(round(capture.get(cv2.CAP_PROP_POS_MSEC)))
        last_ms = max(last_ms, ms)
        if ms < next_ms:
            continue
        # Name the file by the sampling slot so lookups are predictable.
        slot = next_ms
        next_ms += step_ms
        h, w = frame.shape[:2]
        scale = min(1.0, max_side / max(h, w))
        if scale < 1:
            frame = cv2.resize(
                frame,
                (round(w * scale), round(h * scale)),
                interpolation=cv2.INTER_AREA,
            )
        cv2.imwrite(str(out_dir / f"{slot}.jpg"), frame, [cv2.IMWRITE_JPEG_QUALITY, 90])
        written += 1
    capture.release()
    (out_dir / "duration_ms.txt").write_text(f"{last_ms}\n")
    return written


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("videos", nargs="+", type=Path)
    parser.add_argument(
        "--output", type=Path, default=Path("../mobile/build/video_frames")
    )
    parser.add_argument("--step-ms", type=int, default=100)
    parser.add_argument("--max-side", type=int, default=960)
    args = parser.parse_args()
    for video in args.videos:
        count = extract(video, args.output / video.stem, args.step_ms, args.max_side)
        print(f"{video.name}: {count} frames -> {args.output / video.stem}")


if __name__ == "__main__":
    main()
