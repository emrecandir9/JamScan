"""Find every known cover in a whole camera frame, with its outline.

1. Retrieval: frame descriptors vote for references (``FeatureIndex``).
2. Geometry: each of the top candidates is verified with a homography. A
   cover is accepted when enough inliers spread over it and no stronger match
   of another album sits in the same place.
3. Appearance fallback, for covers with little texture: a similarity fit
   places the candidate, the region is warped flat and compared with the
   reference art by SigLIP. It is accepted only when that album is also the
   best match over the whole index, by a margin.

Thresholds come from the shop-video evaluation (docs/S3-03.md): 22 of 23
cover visits found, no wrong album reported.
"""

import logging
from dataclasses import dataclass, field
from time import perf_counter
from typing import Protocol

import cv2
import numpy as np
from PIL import Image

from app.recognition.config import RecognitionSettings
from app.recognition.embedder import OnnxSiglipEmbedder
from app.recognition.feature_index import FeatureIndex
from app.recognition.index import IndexLoadError, ReferenceEntry
from app.recognition.local_features import (
    frame_features,
    overlap,
    plausible_in_frame,
    similarity_fit,
    verify,
)

logger = logging.getLogger(__name__)

GEOMETRY = "geometry"
APPEARANCE = "appearance"


@dataclass(frozen=True)
class FrameSettings:
    candidates: int = 10
    min_inliers: int = 15
    min_coverage: float = 0.25
    strong_inliers: int = 40
    """Enough inliers to accept even when they cover a small part."""
    max_overlap: float = 0.5
    """Largest overlap with a stronger match of another album."""
    fallback_min_points: int = 6
    fallback_min_score: float = 0.78
    fallback_min_margin: float = 0.05
    fallback_max_overlap: float = 0.3


@dataclass(frozen=True)
class FoundCover:
    entry: ReferenceEntry
    quad: np.ndarray
    """Corners (top-left, top-right, bottom-right, bottom-left of the art) in
    pixels of the image passed to :meth:`FrameRecognizer.recognize`."""
    method: str
    score: float
    """Homography inliers for ``geometry``, SigLIP cosine for ``appearance``."""


@dataclass
class FrameResult:
    covers: list[FoundCover]
    timings_ms: dict[str, float] = field(default_factory=dict)


class AppearanceEmbedder(Protocol):
    """What the fallback needs from an embedder (``OnnxSiglipEmbedder``)."""

    def embed_many(self, images: list[Image.Image]) -> np.ndarray: ...


class FrameRecognizer:
    def __init__(
        self,
        index: FeatureIndex,
        appearance: AppearanceEmbedder | None = None,
        settings: FrameSettings = FrameSettings(),
    ) -> None:
        self._index = index
        self._appearance = appearance if index.siglip is not None else None
        self._settings = settings
        self._release_ids = frozenset(e.release_id for e in index.entries)

    @property
    def index_size(self) -> int:
        return len(self._index)

    @property
    def index(self) -> FeatureIndex:
        return self._index

    @property
    def appearance(self) -> AppearanceEmbedder | None:
        """The SigLIP embedder, when the low-texture fallback is on."""
        return self._appearance

    def with_index(self, index: FeatureIndex) -> "FrameRecognizer":
        """The same recognizer on another index (same embedder, settings)."""
        return FrameRecognizer(index, self._appearance, self._settings)

    def knows(self, release_id: str) -> bool:
        """Whether ``release_id`` has a cover in the loaded index."""
        return release_id in self._release_ids

    def recognize(self, image: Image.Image) -> FrameResult:
        timings: dict[str, float] = {}
        started = perf_counter()
        grey = np.asarray(image.convert("L"))
        frame, scale = frame_features(grey)
        timings["features"] = _ms(started)

        started = perf_counter()
        candidates = self._index.candidates(
            frame.descriptors, self._settings.candidates
        )
        timings["retrieval"] = _ms(started)

        started = perf_counter()
        covers = [
            FoundCover(c.entry, c.quad * scale, c.method, c.score)
            for c in self._geometry(candidates, frame)
        ]
        timings["verify"] = _ms(started)

        if self._appearance is not None:
            started = perf_counter()
            found = self._fallback(candidates, frame, scale, image, covers)
            if found is not None:
                covers.append(found)
            timings["appearance"] = _ms(started)
        return FrameResult(covers, timings)

    def _geometry(self, candidates, frame) -> list[FoundCover]:
        s = self._settings
        verified = []
        for row, _votes in candidates:
            result = verify(self._index.reference(row), frame)
            if result is not None:
                verified.append((row, result))
        verified.sort(key=lambda item: -item[1].inliers)
        accepted: list[FoundCover] = []
        for i, (row, result) in enumerate(verified):
            entry = self._index.entries[row]
            stronger = [
                other.quad
                for other_row, other in verified[:i]
                if self._index.entries[other_row].release_id != entry.release_id
            ]
            if any(overlap(result.quad, q) >= s.max_overlap for q in stronger):
                continue
            if result.inliers < s.min_inliers:
                continue
            if result.coverage < s.min_coverage and result.inliers < s.strong_inliers:
                continue
            if any(c.entry.release_id == entry.release_id for c in accepted):
                continue  # a second reference photo of the same release
            accepted.append(FoundCover(entry, result.quad, GEOMETRY, result.inliers))
        return accepted

    def _fallback(self, candidates, frame, scale, image, covers) -> FoundCover | None:
        s = self._settings
        taken = {c.entry.release_id for c in covers}
        rows, quads, crops = [], [], []
        rgb = np.asarray(image.convert("RGB"))
        for row, _votes in candidates:
            if self._index.entries[row].release_id in taken:
                continue
            points, quad = similarity_fit(self._index.reference(row), frame)
            if points < s.fallback_min_points or not plausible_in_frame(
                quad, frame.shape
            ):
                continue
            quad = quad * scale
            if any(overlap(quad, c.quad) > s.fallback_max_overlap for c in covers):
                continue
            rows.append(row)
            quads.append(quad)
            crops.append(Image.fromarray(_warp(rgb, quad)))
        if not rows:
            return None
        embeddings = self._appearance.embed_many(crops)
        reference = self._index.siglip
        release_ids = np.array([e.release_id for e in self._index.entries])
        best: FoundCover | None = None
        for row, quad, query in zip(rows, quads, embeddings, strict=True):
            scores = reference @ query
            own = float(scores[row])
            if own < s.fallback_min_score:
                continue
            # Must also be the best album over the whole index, by a margin.
            others = scores[release_ids != self._index.entries[row].release_id]
            if others.size and own - float(others.max()) < s.fallback_min_margin:
                continue
            if best is None or own > best.score:
                best = FoundCover(self._index.entries[row], quad, APPEARANCE, own)
        return best


def _warp(rgb: np.ndarray, quad: np.ndarray, side: int = 224) -> np.ndarray:
    target = np.float32([[0, 0], [side, 0], [side, side], [0, side]])
    matrix = cv2.getPerspectiveTransform(quad.astype(np.float32), target)
    return cv2.warpPerspective(
        rgb, matrix, (side, side), borderMode=cv2.BORDER_REPLICATE
    )


def _ms(started: float) -> float:
    return round((perf_counter() - started) * 1000, 1)


def load_frame_recognizer(settings: RecognitionSettings) -> FrameRecognizer | None:
    """Build the whole-frame recognizer, or ``None`` when its feature index is
    missing. Without the SigLIP model only the geometry path runs."""
    try:
        index = FeatureIndex.load(settings.feature_index_dir)
    except IndexLoadError as error:
        logger.warning("Frame recognition disabled: %s", error)
        return None
    appearance = None
    if settings.siglip_path.is_file() and index.siglip is not None:
        appearance = OnnxSiglipEmbedder(settings.siglip_path)
    else:
        logger.warning("Low-texture fallback off: SigLIP model or embeddings missing.")
    logger.info("Frame recognition ready with %d reference covers.", len(index))
    return FrameRecognizer(index, appearance)
