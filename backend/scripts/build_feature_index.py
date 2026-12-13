"""Build the local-feature index used by whole-frame recognition (S3-03).

Reads the same dataset format as ``scripts.build_index``: ``covers.csv``
with ``release_id,artist,title,year,image`` (image paths relative to the
dataset folder). Clean, flat cover art works best: photos of a cover with a
background or glare give fewer matching keypoints.

    python -m scripts.build_feature_index --dataset data/reference

With the SigLIP model present (``scripts.export_siglip``), reference
embeddings for the low-texture fallback are stored as well.
"""

import argparse
import sys
from pathlib import Path

import cv2
import numpy as np

from app.recognition.config import DEFAULT_FEATURE_INDEX_DIR, DEFAULT_SIGLIP_PATH
from app.recognition.embedder import OnnxSiglipEmbedder
from app.recognition.feature_index import FeatureIndex, compact
from app.recognition.local_features import reference_features
from app.recognition.preprocess import InvalidImageError, load_image
from scripts.build_index import read_entries


def build(dataset: Path, siglip: OnnxSiglipEmbedder | None) -> FeatureIndex:
    entries, features, embeddings = [], [], []
    rows = read_entries(dataset)
    for number, entry in enumerate(rows, 1):
        path = dataset / entry.image
        try:
            image = load_image(path.read_bytes())
        except (OSError, InvalidImageError) as error:
            print(f"skip {entry.image}: {error}", file=sys.stderr)
            continue
        grey = cv2.cvtColor(np.asarray(image), cv2.COLOR_RGB2GRAY)
        features.append(compact(reference_features(grey)))  # uint8 keeps RAM low
        if siglip is not None:
            embeddings.append(siglip.embed(image))
        entries.append(entry)
        if number % 500 == 0:
            print(f"{number}/{len(rows)}", file=sys.stderr)
    return FeatureIndex(entries, features, np.stack(embeddings) if embeddings else None)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--dataset", type=Path, default=Path("data/reference"))
    parser.add_argument("--output", type=Path, default=DEFAULT_FEATURE_INDEX_DIR)
    parser.add_argument("--siglip", type=Path, default=DEFAULT_SIGLIP_PATH)
    args = parser.parse_args()
    siglip = OnnxSiglipEmbedder(args.siglip) if args.siglip.is_file() else None
    if siglip is None:
        print("SigLIP model not found: the low-texture fallback stays off.")
    index = build(args.dataset, siglip)
    index.save(args.output)
    print(f"Indexed {len(index)} covers into {args.output}")
    return 0 if len(index) else 1


if __name__ == "__main__":
    raise SystemExit(main())
