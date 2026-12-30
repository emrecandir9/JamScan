"""Recognition settings read from environment variables."""

import os
from dataclasses import dataclass, field
from datetime import time
from pathlib import Path

DEFAULT_MODEL_PATH = Path("models/dinov2-small.onnx")
DEFAULT_FEATURE_INDEX_DIR = Path("data/feature_index")
LARGE_FEATURE_INDEX_DIR = Path("data/feature_index_5k")
DEFAULT_SIGLIP_PATH = Path("models/siglip-base-patch16-224.onnx")
DEFAULT_ADDITIONS_DIR = Path("data/catalogue_additions")
DEFAULT_INDEX_MASTERS = Path("datasets/index_masters_5k.csv")
DEFAULT_UPDATE_AT = time(4, 0)

# The 5,000-album index (docs/LARGE_DATASET.md) is preferred when present;
# otherwise the small development index built by scripts.build_index is used.
LARGE_INDEX_DIR = Path("data/index_5k")
DEV_INDEX_DIR = Path("data/index")


def default_index_dir() -> Path:
    """The large index if it has been downloaded or built, else the dev index.

    Paths are relative to the working directory, normally ``backend/``.
    """
    if (LARGE_INDEX_DIR / "embeddings.npy").is_file():
        return LARGE_INDEX_DIR
    return DEV_INDEX_DIR


def default_feature_index_dir() -> Path:
    """The shared 5,000-album feature index (docs/LARGE_DATASET.md) if it has
    been unzipped, else the small one built from ``data/reference``."""
    if (LARGE_FEATURE_INDEX_DIR / "features.npz").is_file():
        return LARGE_FEATURE_INDEX_DIR
    return DEFAULT_FEATURE_INDEX_DIR


@dataclass(frozen=True)
class Thresholds:
    """Cosine-similarity limits that turn ranked candidates into a decision.

    A query is a match when the best score reaches ``match`` and leads the
    runner-up by at least ``margin``. Scores from ``review`` upward are shown
    to the user as candidates. These defaults are provisional until they are
    calibrated on the S2-02 evaluation set.
    """

    match: float = 0.75
    margin: float = 0.05
    review: float = 0.60


@dataclass(frozen=True)
class QualityLimits:
    """Minimum sharpness and brightness accepted before recognition."""

    min_sharpness: float = 15.0
    min_brightness: float = 35.0
    max_brightness: float = 235.0


@dataclass(frozen=True)
class RecognitionSettings:
    model_path: Path = DEFAULT_MODEL_PATH
    index_dir: Path = field(default_factory=default_index_dir)
    feature_index_dir: Path = field(default_factory=default_feature_index_dir)
    siglip_path: Path = DEFAULT_SIGLIP_PATH
    additions_dir: Path = DEFAULT_ADDITIONS_DIR
    """Where covers verified after a failed scan are queued (S3-06,
    docs/S3-06.md)."""
    catalogue_update_at: time | None = DEFAULT_UPDATE_AT
    """Server time at which queued covers are added each day (S4-06);
    ``None`` turns the daily update off."""
    additions_key: str | None = None
    """Key the app must send to add covers; without one, additions are off."""
    additions_per_device_per_hour: int = 10
    additions_per_day: int = 100
    index_masters: Path = DEFAULT_INDEX_MASTERS
    """``release_id,master_id`` of the index albums, so another pressing of
    an indexed album is not added again."""
    top_k: int = 5
    max_upload_bytes: int = 10 * 1024 * 1024
    thresholds: Thresholds = Thresholds()
    quality: QualityLimits = QualityLimits()

    @classmethod
    def from_env(cls) -> "RecognitionSettings":
        defaults = cls()
        return cls(
            model_path=Path(os.environ.get("JAMSCAN_MODEL_PATH", DEFAULT_MODEL_PATH)),
            index_dir=Path(os.environ.get("JAMSCAN_INDEX_DIR", default_index_dir())),
            feature_index_dir=Path(
                os.environ.get("JAMSCAN_FEATURE_INDEX_DIR", default_feature_index_dir())
            ),
            siglip_path=Path(
                os.environ.get("JAMSCAN_SIGLIP_PATH", DEFAULT_SIGLIP_PATH)
            ),
            additions_dir=Path(
                os.environ.get("JAMSCAN_ADDITIONS_DIR", DEFAULT_ADDITIONS_DIR)
            ),
            catalogue_update_at=parse_update_at(
                os.environ.get("JAMSCAN_CATALOGUE_UPDATE_AT", "04:00")
            ),
            additions_key=os.environ.get("JAMSCAN_ADDITIONS_KEY", "").strip() or None,
            additions_per_device_per_hour=int(
                os.environ.get(
                    "JAMSCAN_ADDITIONS_PER_DEVICE_HOUR",
                    defaults.additions_per_device_per_hour,
                )
            ),
            additions_per_day=int(
                os.environ.get("JAMSCAN_ADDITIONS_PER_DAY", defaults.additions_per_day)
            ),
            index_masters=Path(
                os.environ.get("JAMSCAN_INDEX_MASTERS", DEFAULT_INDEX_MASTERS)
            ),
            top_k=int(os.environ.get("JAMSCAN_TOP_K", defaults.top_k)),
            thresholds=Thresholds(
                match=_float_env("JAMSCAN_MATCH_THRESHOLD", defaults.thresholds.match),
                margin=_float_env("JAMSCAN_MATCH_MARGIN", defaults.thresholds.margin),
                review=_float_env(
                    "JAMSCAN_REVIEW_THRESHOLD", defaults.thresholds.review
                ),
            ),
        )


def _float_env(name: str, default: float) -> float:
    value = os.environ.get(name)
    return default if value is None else float(value)


def parse_update_at(value: str) -> time | None:
    """``"HH:MM"`` (24-hour, server time), or ``None`` for ``"off"``/empty."""
    value = value.strip().lower()
    if value in ("", "off", "none"):
        return None
    try:
        hours, minutes = value.split(":")
        return time(int(hours), int(minutes))
    except ValueError as error:
        raise ValueError(
            f"JAMSCAN_CATALOGUE_UPDATE_AT must be HH:MM or off, not {value!r}"
        ) from error
