"""Local-feature index of the reference covers, for whole-frame recognition.

An index directory, written by ``scripts.build_feature_index``, holds:

- ``features.npz``: every reference's keypoints and RootSIFT descriptors
  (stored as ``uint8``, see :func:`compact`), concatenated, with
  per-reference offsets and image sizes.
- ``siglip.npy``: one SigLIP embedding per reference, for the low-texture
  fallback (optional; without it the fallback is off).
- ``manifest.json``: feature settings and one entry per reference.

At load, up to :data:`VOTE_DESCRIPTORS` descriptors per reference go into a
FAISS index. Each frame descriptor votes for the reference that owns its
nearest neighbour, and the references with the most votes are verified.

Descriptors stay ``uint8`` in memory and are turned back into unit float
vectors only for the few references verified per frame, so the 5,000-cover
index loads with a 2.4 GB peak instead of 8.4 GB (measured 2026-12-01).
"""

import collections
import json
from dataclasses import asdict
from pathlib import Path

import faiss
import numpy as np

from app.recognition.index import IndexLoadError, ReferenceEntry
from app.recognition.local_features import (
    REFERENCE_FEATURES,
    REFERENCE_SIDE,
    Features,
)

FEATURES_FILE = "features.npz"
SIGLIP_FILE = "siglip.npy"
MANIFEST_FILE = "manifest.json"
FEATURE_VERSION = f"rootsift-{REFERENCE_SIDE}up-{REFERENCE_FEATURES}-u8-v2"

VOTE_DESCRIPTORS = 500
"""Descriptors per reference in the voting index (a fixed random subset)."""

EXACT_SEARCH_LIMIT = 50_000
"""Below this many descriptors the voting index is exact (flat)."""

QUANTIZE_SCALE = 512
"""RootSIFT components of unit descriptors stay below about 0.4, so scaling
by 512 fits them in a byte with no clipping in practice."""


class FeatureIndex:
    def __init__(
        self,
        entries: list[ReferenceEntry],
        features: list[Features],
        siglip: np.ndarray | None = None,
        nprobe: int = 4,
    ) -> None:
        if len(entries) != len(features):
            raise IndexLoadError("Entries and features do not line up.")
        if siglip is not None and len(siglip) != len(entries):
            raise IndexLoadError("Entries and SigLIP embeddings do not line up.")
        self.entries = entries
        self.features = [compact(f) for f in features]
        self.siglip = None if siglip is None else siglip.astype(np.float32)
        self._nprobe = nprobe
        self._owner, self._search = self._build_vote_index(nprobe)
        # Rows of one release (several photos) must not compete for votes.
        codes = {
            r: i for i, r in enumerate(dict.fromkeys(e.release_id for e in entries))
        }
        self._release = np.array([codes[e.release_id] for e in entries], np.int32)

    def __len__(self) -> int:
        return len(self.entries)

    def extended(
        self,
        entries: list[ReferenceEntry],
        features: list[Features],
        siglip: list[np.ndarray] | None = None,
    ) -> "FeatureIndex":
        """A new index with these references appended; this one is unchanged.

        The existing references' arrays are shared, not copied: only the
        voting index is built again (about 20 s for 5,000 covers)."""
        if (self.siglip is None) != (siglip is None):
            raise ValueError("Give SigLIP embeddings exactly when the index has them.")
        joined = None
        if self.siglip is not None:
            rows = np.asarray(siglip, np.float32).reshape(-1, self.siglip.shape[1])
            joined = np.concatenate([self.siglip, rows])
        return FeatureIndex(
            self.entries + list(entries),
            self.features + list(features),
            joined,
            self._nprobe,
        )

    def reference(self, row: int) -> Features:
        """Reference ``row`` with unit float descriptors, for verification."""
        f = self.features[row]
        return Features(f.points, _unit(f.descriptors), f.shape)

    def _build_vote_index(self, nprobe: int) -> tuple[np.ndarray, faiss.Index]:
        chunks, owners = [], []
        for i, f in enumerate(self.features):
            d = f.descriptors
            if len(d) > VOTE_DESCRIPTORS:
                pick = np.random.default_rng(i).choice(
                    len(d), VOTE_DESCRIPTORS, replace=False
                )
                d = d[pick]
            chunks.append(d)
            owners.append(np.full(len(d), i, np.int32))
        data = np.concatenate(chunks) if chunks else np.zeros((0, 128), np.uint8)
        owner = np.concatenate(owners) if owners else np.zeros(0, np.int32)
        if len(data) < EXACT_SEARCH_LIMIT:
            index = faiss.IndexFlatL2(128)
        else:
            lists = min(1024, len(data) // 64)
            index = faiss.IndexIVFScalarQuantizer(
                faiss.IndexFlatL2(128), 128, lists, faiss.ScalarQuantizer.QT_8bit
            )
            sample = np.random.default_rng(0).choice(
                len(data), min(len(data), 200_000), replace=False
            )
            index.train(_unit(data[np.sort(sample)]))
            index.nprobe = nprobe
        # Added in batches so a float copy of every vote descriptor never
        # exists at once.
        for start in range(0, len(data), 100_000):
            index.add(_unit(data[start : start + 100_000]))
        return owner, index

    def candidates(
        self, descriptors: np.ndarray, top: int = 10, ratio: float = 0.85
    ) -> list[tuple[int, int]]:
        """``(reference row, votes)`` for the references with most votes.

        A frame descriptor whose two nearest neighbours belong to different
        releases only votes when the nearest is clearly closer, so shared
        patterns (logos, text) do not count."""
        if len(descriptors) == 0 or len(self) == 0:
            return []
        dist, idx = self._search.search(
            np.ascontiguousarray(descriptors, np.float32), 2
        )
        votes: collections.Counter[int] = collections.Counter()
        for (d1, d2), (i1, i2) in zip(dist, idx, strict=True):
            if i1 < 0:
                continue
            owner = int(self._owner[i1])
            if (
                i2 >= 0
                and self._release[self._owner[i2]] != self._release[owner]
                and d1 > ratio**2 * d2
            ):
                continue
            votes[owner] += 1
        return votes.most_common(top)

    def save(self, directory: Path) -> None:
        directory.mkdir(parents=True, exist_ok=True)
        counts = np.array([len(f.points) for f in self.features], np.int64)
        np.savez(
            directory / FEATURES_FILE,
            points=_concat([f.points for f in self.features], 2),
            descriptors=_concat([f.descriptors for f in self.features], 128, np.uint8),
            offsets=np.concatenate([[0], np.cumsum(counts)]),
            shapes=np.array([f.shape for f in self.features], np.int32).reshape(-1, 2),
        )
        if self.siglip is not None:
            np.save(directory / SIGLIP_FILE, self.siglip)
        else:
            (directory / SIGLIP_FILE).unlink(missing_ok=True)
        manifest = {
            "feature_version": FEATURE_VERSION,
            "count": len(self),
            "entries": [asdict(e) for e in self.entries],
        }
        (directory / MANIFEST_FILE).write_text(
            json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )

    @classmethod
    def load(cls, directory: Path, nprobe: int = 4) -> "FeatureIndex":
        try:
            manifest = json.loads(
                (directory / MANIFEST_FILE).read_text(encoding="utf-8")
            )
            with np.load(directory / FEATURES_FILE, allow_pickle=False) as data:
                offsets, points = data["offsets"], data["points"]
                descriptors = data["descriptors"]
                shapes = data["shapes"]
            siglip_path = directory / SIGLIP_FILE
            siglip = (
                np.load(siglip_path, allow_pickle=False)
                if siglip_path.exists()
                else None
            )
            entries = [ReferenceEntry(**e) for e in manifest["entries"]]
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise IndexLoadError(
                f"Cannot read the feature index in {directory}."
            ) from error
        if manifest.get("feature_version") != FEATURE_VERSION:
            raise IndexLoadError("Feature index built with other settings. Rebuild it.")
        features = [
            Features(
                points[a:b],
                descriptors[a:b],
                (int(shape[0]), int(shape[1])),
            )
            for a, b, shape in zip(offsets[:-1], offsets[1:], shapes, strict=True)
        ]
        return cls(entries, features, siglip, nprobe)


def compact(features: Features) -> Features:
    """``features`` with ``uint8`` descriptors, a quarter of the float size.
    Already compact features are returned unchanged."""
    if features.descriptors.dtype == np.uint8:
        return features
    scaled = np.rint(features.descriptors * QUANTIZE_SCALE)
    return Features(
        features.points, np.clip(scaled, 0, 255).astype(np.uint8), features.shape
    )


def _unit(descriptors: np.ndarray) -> np.ndarray:
    """``uint8`` descriptors back as unit-length float32 rows."""
    d = descriptors.astype(np.float32)
    d /= np.maximum(np.linalg.norm(d, axis=1, keepdims=True), 1e-12)
    return d


def _concat(
    arrays: list[np.ndarray], width: int, dtype: type = np.float32
) -> np.ndarray:
    if not arrays:
        return np.zeros((0, width), dtype)
    return np.concatenate(arrays).astype(dtype, copy=False)
