"""Local features (RootSIFT) and geometric verification of covers in a frame.

A reference cover is found in a camera frame when enough of its keypoints
match keypoints in the frame under one homography. The homography also gives
the cover's outline (its four corners in frame pixels), so the phone does not
need its own cover detector.
"""

from dataclasses import dataclass

import cv2
import numpy as np

REFERENCE_SIDE = 1024
"""References are resized so their longer side has this length. Small images
are upscaled: a 500 px cover with little texture (Dark Side of the Moon)
gives about 30 keypoints, too few to match, and about 150 at 1024 px."""

REFERENCE_FEATURES = 1500
FRAME_SIDE = 960
FRAME_FEATURES = 4000


@dataclass(frozen=True)
class Features:
    """Keypoint positions ``(n, 2)`` and unit-length RootSIFT descriptors
    ``(n, 128)`` of one image, and the image size as ``(height, width)``."""

    points: np.ndarray
    descriptors: np.ndarray
    shape: tuple[int, int]


def extract(grey: np.ndarray, max_features: int) -> Features:
    sift = cv2.SIFT_create(nfeatures=max_features)
    keypoints, descriptors = sift.detectAndCompute(grey, None)
    shape = (int(grey.shape[0]), int(grey.shape[1]))
    if descriptors is None or len(keypoints) == 0:
        return Features(
            np.zeros((0, 2), np.float32), np.zeros((0, 128), np.float32), shape
        )
    descriptors = descriptors / (descriptors.sum(1, keepdims=True) + 1e-7)
    return Features(
        np.float32([k.pt for k in keypoints]),
        np.sqrt(descriptors).astype(np.float32),
        shape,
    )


def resize_longer_side(grey: np.ndarray, side: int, upscale: bool) -> np.ndarray:
    scale = side / max(grey.shape)
    if scale == 1 or (scale > 1 and not upscale):
        return grey
    size = (max(1, round(grey.shape[1] * scale)), max(1, round(grey.shape[0] * scale)))
    method = cv2.INTER_AREA if scale < 1 else cv2.INTER_CUBIC
    return cv2.resize(grey, size, interpolation=method)


def reference_features(grey: np.ndarray) -> Features:
    return extract(
        resize_longer_side(grey, REFERENCE_SIDE, upscale=True), REFERENCE_FEATURES
    )


def frame_features(grey: np.ndarray) -> tuple[Features, np.ndarray]:
    """Features of a frame scaled to :data:`FRAME_SIDE`, and the ``(x, y)``
    factors that turn their coordinates back into the original frame's
    pixels."""
    small = resize_longer_side(grey, FRAME_SIDE, upscale=False)
    scale = np.float32([grey.shape[1] / small.shape[1], grey.shape[0] / small.shape[0]])
    return extract(small, FRAME_FEATURES), scale


def match(
    reference: np.ndarray, frame: np.ndarray, ratio: float = 0.8
) -> tuple[np.ndarray, np.ndarray]:
    """Exact nearest-neighbour matches from frame to reference descriptors
    that pass Lowe's ratio test. Returns index arrays into ``reference`` and
    ``frame``.

    Matching from the frame side keeps two copies of one album in a frame
    from cancelling out: each frame point only competes with other points of
    the same reference.
    """
    empty = np.zeros(0, np.intp)
    if len(reference) < 2 or len(frame) < 2:
        return empty, empty
    similarity = frame @ reference.T
    top2 = np.argpartition(-similarity, 1, axis=1)[:, :2]
    rows = np.arange(len(frame))
    s0 = similarity[rows, top2[:, 0]]
    s1 = similarity[rows, top2[:, 1]]
    best = np.where(s1 > s0, top2[:, 1], top2[:, 0])
    # Unit vectors: squared distance = 2 - 2 * cosine.
    d_best = np.maximum(2 - 2 * np.maximum(s0, s1), 0)
    d_second = np.maximum(2 - 2 * np.minimum(s0, s1), 0)
    keep = d_best < ratio**2 * d_second
    return best[keep], rows[keep]


@dataclass(frozen=True)
class Verification:
    """A reference located in a frame: ``quad`` holds its corners (top-left,
    top-right, bottom-right, bottom-left) in frame-feature pixels."""

    inliers: int
    quad: np.ndarray
    coverage: float
    """Area of the inliers' convex hull divided by the quad's area."""


def _corners(shape: tuple[int, int]) -> np.ndarray:
    h, w = shape
    return np.float32([[0, 0], [w, 0], [w, h], [0, h]])


def _angles_ok(quad: np.ndarray, low: float = 45, high: float = 135) -> bool:
    for i in range(4):
        a, b, c = quad[i - 1], quad[i], quad[(i + 1) % 4]
        v1, v2 = a - b, c - b
        cos = np.dot(v1, v2) / (np.linalg.norm(v1) * np.linalg.norm(v2) + 1e-9)
        if not low <= np.degrees(np.arccos(np.clip(cos, -1, 1))) <= high:
            return False
    return True


def _upright_convex(quad: np.ndarray) -> bool:
    """Finite, convex, and with the corners in the reference's order (a
    mirrored outline is never a real cover)."""
    if not np.isfinite(quad).all() or not cv2.isContourConvex(quad):
        return False
    return cv2.contourArea(quad, oriented=True) > 0


def _hull_area(points: np.ndarray) -> float:
    if len(points) < 3:
        return 0.0
    return float(cv2.contourArea(cv2.convexHull(points.astype(np.float32))))


def verify(reference: Features, frame: Features) -> Verification | None:
    """Fit a homography from ``reference`` to ``frame``; ``None`` when there
    are too few matches or the outline is not a plausible cover."""
    ref_idx, frame_idx = match(reference.descriptors, frame.descriptors)
    if len(ref_idx) < 8:
        return None
    src = reference.points[ref_idx]
    dst = frame.points[frame_idx]
    homography, mask = cv2.findHomography(
        src, dst, cv2.USAC_MAGSAC, 6.0, maxIters=2000, confidence=0.999
    )
    if homography is None:
        return None
    quad = cv2.perspectiveTransform(_corners(reference.shape)[None], homography)[0]
    if not _upright_convex(quad) or not _angles_ok(quad):
        return None
    sides = [np.linalg.norm(quad[i] - quad[(i + 1) % 4]) for i in range(4)]
    if min(sides) < 40 or max(sides) / min(sides) > 3:
        return None
    inlier = mask.ravel() > 0
    if inlier.sum() < 4:
        return None
    h, w = reference.shape
    ref_spread = _hull_area(src[inlier]) / float(w * h)
    coverage = _hull_area(dst[inlier]) / max(float(cv2.contourArea(quad)), 1.0)
    if ref_spread < 0.04 or coverage < 0.04:
        return None
    return Verification(int(inlier.sum()), quad, coverage)


def similarity_fit(
    reference: Features, frame: Features, min_extent: float = 0.15
) -> tuple[int, np.ndarray]:
    """Fit rotation, uniform scale and shift (4 degrees of freedom) instead
    of a homography. Low-texture covers often match only in one small area,
    where a homography is unstable but a similarity still places the cover.

    Returns the number of distinct inlier points in the frame and the quad;
    ``(0, empty)`` when the fit fails or the inliers span less than
    ``min_extent`` of the cover's width (a few points on a small logo can
    place a cover-sized quad almost anywhere).
    """
    none = (0, np.zeros((0, 2), np.float32))
    ref_idx, frame_idx = match(reference.descriptors, frame.descriptors)
    if len(ref_idx) < 6:
        return none
    dst = frame.points[frame_idx]
    transform, mask = cv2.estimateAffinePartial2D(
        reference.points[ref_idx],
        dst,
        method=cv2.RANSAC,
        ransacReprojThreshold=6.0,
        maxIters=2000,
        confidence=0.999,
    )
    if transform is None:
        return none
    quad = cv2.transform(_corners(reference.shape)[None], transform)[0]
    inliers = dst[mask.ravel() > 0]
    if len(inliers) == 0 or not _upright_convex(quad):
        return none
    extent = np.linalg.norm(inliers.max(0) - inliers.min(0))
    if extent < min_extent * np.linalg.norm(quad[1] - quad[0]):
        return none
    # Several reference points may land on one frame point: count places.
    distinct = len({(round(float(x)), round(float(y))) for x, y in inliers})
    return distinct, quad


def plausible_in_frame(quad: np.ndarray, shape: tuple[int, int]) -> bool:
    """A cover-sized quad that is mostly inside the frame."""
    h, w = shape
    side = float(np.linalg.norm(quad[1] - quad[0]))
    if not 0.15 * min(h, w) <= side <= 1.3 * max(h, w):
        return False
    cx, cy = quad.mean(0)
    if not (0 <= cx <= w and 0 <= cy <= h):
        return False
    inside, _ = cv2.intersectConvexConvex(quad.astype(np.float32), _corners(shape))
    return inside >= 0.6 * cv2.contourArea(quad.astype(np.float32))


def overlap(a: np.ndarray, b: np.ndarray) -> float:
    """Intersection area over the smaller quad's area."""
    a, b = a.astype(np.float32), b.astype(np.float32)
    inter, _ = cv2.intersectConvexConvex(a, b)
    return inter / max(1e-6, min(cv2.contourArea(a), cv2.contourArea(b)))
