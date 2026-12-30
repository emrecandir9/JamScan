"""Growing the cover catalogue after the 5,000-album index (S3-06).

Two ways in, both ending in the same feature-index files:

- **Batch** (``scripts.add_to_feature_index``): covers fetched for more
  albums are described and appended to a copy of an existing index. Only the
  new covers are processed; the FAISS voting index is rebuilt when the server
  loads the copy, as it is for every index.
- **From a failed scan** (``POST /catalogue/additions``): the user picked
  the album by manual search. The album's Discogs cover is checked against
  the user's photo and, when the photo really shows that cover, queued in a
  dataset folder. Every day at a set time (04:00 by default),
  ``catalogue_updater`` adds the queue to the running recognizer and saves the
  grown index; the batch script can also append the queue to index files.

Index files on disk are never edited in place.
"""

import csv
import ctypes
import json
import sys
import threading
from collections.abc import Callable
from dataclasses import asdict, dataclass, field
from pathlib import Path

import cv2
import numpy as np
from PIL import Image

from app.recognition.feature_index import (
    FEATURE_VERSION,
    FEATURES_FILE,
    MANIFEST_FILE,
    SIGLIP_FILE,
    _unit,
    compact,
)
from app.recognition.index import IndexLoadError, ReferenceEntry
from app.recognition.local_features import (
    Features,
    frame_features,
    reference_features,
    verify,
)
from app.recognition.preprocess import InvalidImageError, load_image

MIN_COVER_SIDE = 300
"""Covers smaller than this (pixels, shorter side) are thumbnails."""

MIN_KEYPOINTS = 100
"""Fewer keypoints than this and geometry cannot find the cover in a frame;
plain covers still work through SigLIP, but are left for a person to add."""

MAX_ASPECT = 1.15
"""Front covers are square. A wider image is often a photo of the record,
a gatefold or a back cover: kept, but flagged for review."""

# Same acceptance as a geometry match in FrameRecognizer (frame_recognizer.py).
MIN_INLIERS = 15
MIN_COVERAGE = 0.25
STRONG_INLIERS = 80

COVER_COLUMNS = ("release_id", "artist", "title", "year", "image")
SOURCE_COLUMNS = ("release_id", "master_id", "source", "image_url")
ADDITION_COLUMNS = ("release_id", "inliers", "coverage", "warnings")


def grey(image: Image.Image) -> np.ndarray:
    return cv2.cvtColor(np.asarray(image.convert("RGB")), cv2.COLOR_RGB2GRAY)


def describe_cover(image: Image.Image) -> Features:
    """Reference features of one cover, compact as stored in the index."""
    return compact(reference_features(grey(image)))


@dataclass(frozen=True)
class CoverCheck:
    """``problems`` reject a cover; ``warnings`` keep it but ask for review."""

    problems: tuple[str, ...]
    warnings: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return not self.problems


def check_cover(image: Image.Image, features: Features) -> CoverCheck:
    width, height = image.size
    problems, warnings = [], []
    if min(width, height) < MIN_COVER_SIDE:
        problems.append("too_small")
    if len(features.points) < MIN_KEYPOINTS:
        problems.append("few_keypoints")
    if max(width, height) / max(1, min(width, height)) > MAX_ASPECT:
        warnings.append("not_square")
    return CoverCheck(tuple(problems), tuple(warnings))


@dataclass(frozen=True)
class PhotoMatch:
    inliers: int
    coverage: float


def match_photo(cover: Features, photo: Image.Image) -> PhotoMatch | None:
    """The cover found in the user's photo under one homography, with the
    thresholds a live scan uses; ``None`` when the photo shows another
    cover (or none)."""
    frame, _scale = frame_features(grey(photo))
    result = verify(
        Features(cover.points, _unit(cover.descriptors), cover.shape), frame
    )
    if result is None or result.inliers < MIN_INLIERS:
        return None
    if result.coverage < MIN_COVERAGE and result.inliers < STRONG_INLIERS:
        return None
    return PhotoMatch(result.inliers, round(float(result.coverage), 3))


@dataclass
class Described:
    """Covers of dataset folders, ready to append, and what was left out."""

    entries: list[ReferenceEntry] = field(default_factory=list)
    features: list[Features] = field(default_factory=list)
    embeddings: list[np.ndarray] = field(default_factory=list)
    added: list[dict] = field(default_factory=list)
    rejected: list[dict] = field(default_factory=list)


def describe_datasets(
    datasets: list[Path],
    known_releases: set[str],
    known_masters: set[str],
    embed: Callable[[Image.Image], np.ndarray] | None,
    log: Callable[[str], None] = lambda message: None,
) -> Described:
    """Describe the covers of ``datasets`` (``covers.csv`` + images) that are
    not known yet and pass :func:`check_cover`. ``embed`` gives the SigLIP
    embedding, when the index has them. ``known_masters`` grows as covers
    are added, so one master is added once."""
    found = Described()
    seen = set(known_releases)
    for dataset in datasets:
        masters = {
            r["release_id"]: r.get("master_id", "")
            for r in read_rows(dataset / "sources.csv")
        }
        for row in read_rows(dataset / "covers.csv"):
            release_id = row["release_id"]
            if release_id in seen or (masters.get(release_id) or "-") in known_masters:
                continue
            seen.add(release_id)
            path = dataset / row["image"]
            try:
                image = load_image(path.read_bytes())
            except (OSError, InvalidImageError):
                found.rejected.append(
                    {"release_id": release_id, "reason": "unreadable"}
                )
                continue
            described = describe_cover(image)
            check = check_cover(image, described)
            if not check.ok:
                found.rejected.append(
                    {"release_id": release_id, "reason": " ".join(check.problems)}
                )
                continue
            year = row.get("year", "")
            found.entries.append(
                ReferenceEntry(
                    release_id,
                    row["artist"],
                    row["title"],
                    int(year) if year.isdigit() else None,
                    path.as_posix(),
                )
            )
            found.features.append(described)
            if embed is not None:
                found.embeddings.append(embed(image))
            found.added.append(
                {
                    "release_id": release_id,
                    "artist": row["artist"],
                    "title": row["title"],
                    "keypoints": len(described.points),
                    "warnings": " ".join(check.warnings),
                }
            )
            if master := masters.get(release_id):
                known_masters.add(master)
            if len(found.entries) % 50 == 0:
                log(f"described {len(found.entries)} covers")
    return found


# Index files ---------------------------------------------------------------


@dataclass
class RawIndex:
    """The arrays of an index folder, without the FAISS voting index (which
    takes minutes and gigabytes to build for 5,000 covers)."""

    entries: list[ReferenceEntry]
    points: np.ndarray
    descriptors: np.ndarray
    offsets: np.ndarray
    shapes: np.ndarray
    siglip: np.ndarray | None

    @classmethod
    def load(cls, directory: Path) -> "RawIndex":
        try:
            manifest = json.loads(
                (directory / MANIFEST_FILE).read_text(encoding="utf-8")
            )
            with np.load(directory / FEATURES_FILE, allow_pickle=False) as data:
                arrays = {
                    k: data[k] for k in ("points", "descriptors", "offsets", "shapes")
                }
            siglip_path = directory / SIGLIP_FILE
            siglip = np.load(siglip_path) if siglip_path.exists() else None
            entries = [ReferenceEntry(**e) for e in manifest["entries"]]
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise IndexLoadError(
                f"Cannot read the feature index in {directory}."
            ) from error
        if manifest.get("feature_version") != FEATURE_VERSION:
            raise IndexLoadError("Feature index built with other settings. Rebuild it.")
        return cls(entries, siglip=siglip, **arrays)

    def release_ids(self) -> set[str]:
        return {e.release_id for e in self.entries}

    def append(
        self,
        entries: list[ReferenceEntry],
        features: list[Features],
        embeddings: list[np.ndarray] | None,
    ) -> None:
        if len(entries) != len(features):
            raise ValueError("Entries and features do not line up.")
        if (self.siglip is None) != (embeddings is None):
            raise ValueError("Give SigLIP embeddings exactly when the index has them.")
        if not entries:
            return
        features = [compact(f) for f in features]
        counts = np.array([len(f.points) for f in features], np.int64)
        self.entries = self.entries + list(entries)
        self.points = np.concatenate(
            [self.points, *[f.points.astype(np.float32) for f in features]]
        )
        self.descriptors = np.concatenate(
            [self.descriptors, *[f.descriptors for f in features]]
        )
        self.offsets = np.concatenate(
            [self.offsets, self.offsets[-1] + np.cumsum(counts)]
        )
        self.shapes = np.concatenate(
            [self.shapes, np.array([f.shape for f in features], np.int32)]
        )
        if embeddings is not None:
            self.siglip = np.concatenate(
                [self.siglip, np.stack(embeddings).astype(np.float32)]
            )

    def save(self, directory: Path) -> None:
        """Same files as ``FeatureIndex.save``."""
        directory.mkdir(parents=True, exist_ok=True)
        np.savez(
            directory / FEATURES_FILE,
            points=self.points,
            descriptors=self.descriptors,
            offsets=self.offsets,
            shapes=self.shapes,
        )
        if self.siglip is not None:
            np.save(directory / SIGLIP_FILE, self.siglip)
        manifest = {
            "feature_version": FEATURE_VERSION,
            "count": len(self.entries),
            "entries": [asdict(e) for e in self.entries],
        }
        (directory / MANIFEST_FILE).write_text(
            json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )


def folder_size_mb(directory: Path) -> float:
    return sum(p.stat().st_size for p in directory.iterdir() if p.is_file()) / 2**20


def peak_memory_mb() -> float | None:
    """Peak resident memory of this process, or ``None`` if unknown."""
    if sys.platform == "win32":

        class Counters(ctypes.Structure):
            _fields_ = [
                ("cb", ctypes.c_ulong),
                ("PageFaultCount", ctypes.c_ulong),
                ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t),
                ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                ("PagefileUsage", ctypes.c_size_t),
                ("PeakPagefileUsage", ctypes.c_size_t),
            ]

        counters = Counters()
        counters.cb = ctypes.sizeof(counters)
        kernel32 = ctypes.WinDLL("kernel32")
        kernel32.GetCurrentProcess.restype = ctypes.c_void_p
        psapi = ctypes.WinDLL("psapi")
        psapi.GetProcessMemoryInfo.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(Counters),
            ctypes.c_ulong,
        ]
        if not psapi.GetProcessMemoryInfo(
            kernel32.GetCurrentProcess(), ctypes.byref(counters), counters.cb
        ):
            return None
        return counters.PeakWorkingSetSize / 2**20
    try:
        import resource
    except ImportError:
        return None
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return peak / 2**20 if sys.platform == "darwin" else peak / 2**10


# Additions queue ------------------------------------------------------------


def read_rows(path: Path) -> list[dict[str, str]]:
    if not path.is_file():
        return []
    with path.open(newline="", encoding="utf-8") as file:
        return [
            {k: (v or "").strip() for k, v in row.items()}
            for row in csv.DictReader(file)
        ]


def _append_row(path: Path, columns: tuple[str, ...], row: dict) -> None:
    new = not path.is_file()
    with path.open("a", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(
            file, fieldnames=columns, lineterminator="\n", extrasaction="ignore"
        )
        if new:
            writer.writeheader()
        writer.writerow(row)


@dataclass(frozen=True)
class Addition:
    release_id: str
    artist: str
    title: str
    year: int | None
    master_id: str
    image_url: str
    image: bytes
    inliers: int
    coverage: float
    warnings: tuple[str, ...] = ()


class AdditionQueue:
    """Covers verified against a user's photo, waiting for the batch script.

    The folder is a dataset in the format of ``scripts.fetch_master_covers``
    (``covers.csv``, ``sources.csv``, ``images/``), plus ``additions.csv``
    with the verification result. The user's photo is not kept.
    """

    def __init__(self, directory: Path) -> None:
        self.directory = directory
        self.lock = threading.Lock()
        """Held while the queue is written or read for an update."""

    def queued(self) -> set[str]:
        return {r["release_id"] for r in read_rows(self.directory / "covers.csv")}

    def masters(self) -> set[str]:
        """Discogs masters of the queued covers."""
        return {
            m
            for r in read_rows(self.directory / "sources.csv")
            if (m := r.get("master_id"))
        }

    def add(self, addition: Addition) -> bool:
        """Queue ``addition``; ``False`` if that release is already queued."""
        with self.lock:
            if addition.release_id in self.queued():
                return False
            images = self.directory / "images"
            images.mkdir(parents=True, exist_ok=True)
            name = f"{addition.release_id}.jpg"
            temporary = images / f"{name}.part"
            temporary.write_bytes(addition.image)
            temporary.replace(images / name)
            _append_row(
                self.directory / "sources.csv",
                SOURCE_COLUMNS,
                {
                    "release_id": addition.release_id,
                    "master_id": addition.master_id,
                    "source": "scan",
                    "image_url": addition.image_url,
                },
            )
            _append_row(
                self.directory / "additions.csv",
                ADDITION_COLUMNS,
                {
                    "release_id": addition.release_id,
                    "inliers": addition.inliers,
                    "coverage": addition.coverage,
                    "warnings": " ".join(addition.warnings),
                },
            )
            # covers.csv last: a row there means the image is in place.
            _append_row(
                self.directory / "covers.csv",
                COVER_COLUMNS,
                {
                    "release_id": addition.release_id,
                    "artist": addition.artist,
                    "title": addition.title,
                    "year": addition.year or "",
                    "image": f"images/{name}",
                },
            )
            return True
