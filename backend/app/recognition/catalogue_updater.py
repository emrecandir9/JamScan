"""Add queued catalogue covers once a day, at a set time (S3-06, S4-06).

Covers verified after failed scans wait in the additions queue
(:class:`app.recognition.catalogue.AdditionQueue`). Every day at
``JAMSCAN_CATALOGUE_UPDATE_AT`` (default 04:00, server time), if covers are
waiting, the updater:

1. describes the new covers (RootSIFT, plus SigLIP when the index has it);
2. builds a new recognizer from the current index plus those covers. The
   current covers' arrays are shared, so only the voting index is built
   again (about 20 s for 5,000 covers) while the old one keeps serving;
3. swaps it in. Requests that are running finish on the old recognizer, and
   the next ones use the new one. If anything fails, the old one stays;
4. saves the grown index to ``<additions dir>/feature_index`` (written next
   to it, then renamed into place), with ``based_on.json`` naming the index
   it grew from. At startup the server loads it instead of that base index,
   so added covers survive a restart. A different base index (a new release)
   makes the server ignore it; the queue is added again at the next run.
"""

import json
import logging
import shutil
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from datetime import time as clock_time
from pathlib import Path

from app.recognition.catalogue import AdditionQueue, describe_datasets
from app.recognition.feature_index import MANIFEST_FILE, FeatureIndex
from app.recognition.frame_recognizer import FrameRecognizer

logger = logging.getLogger(__name__)

GROWN_INDEX = "feature_index"
BASED_ON_FILE = "based_on.json"


@dataclass(frozen=True)
class UpdateResult:
    finished_at: str
    added: list[str] = field(default_factory=list)
    rejected: list[str] = field(default_factory=list)
    covers: int = 0
    """References in the recognizer after the update."""
    seconds: float = 0.0
    saved: bool = False
    """Whether the grown index was written to disk."""
    error: str | None = None


# Index files -----------------------------------------------------------------


def manifest_count(directory: Path) -> int | None:
    try:
        manifest = json.loads((directory / MANIFEST_FILE).read_text(encoding="utf-8"))
        return int(manifest["count"])
    except (OSError, ValueError, KeyError, TypeError):
        return None


def grown_index_dir(additions_dir: Path, base_dir: Path) -> Path | None:
    """The saved grown index, if it was grown from ``base_dir`` as it is now."""
    grown = additions_dir / GROWN_INDEX
    try:
        based_on = json.loads((grown / BASED_ON_FILE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if Path(based_on.get("base_dir", "")).resolve() != base_dir.resolve():
        return None
    if based_on.get("base_covers") != manifest_count(base_dir):
        return None
    return grown if manifest_count(grown) is not None else None


def save_grown_index(
    index: FeatureIndex, directory: Path, base_dir: Path, base_covers: int
) -> None:
    """Write ``index`` to ``directory``, replacing it only once complete."""
    temporary = directory.with_name(directory.name + ".new")
    old = directory.with_name(directory.name + ".old")
    shutil.rmtree(temporary, ignore_errors=True)
    index.save(temporary)
    (temporary / BASED_ON_FILE).write_text(
        json.dumps(
            {"base_dir": base_dir.as_posix(), "base_covers": base_covers}, indent=2
        )
        + "\n",
        encoding="utf-8",
    )
    shutil.rmtree(old, ignore_errors=True)
    if directory.exists():
        directory.rename(old)
    temporary.rename(directory)
    shutil.rmtree(old, ignore_errors=True)


def next_run_after(moment: datetime, run_at: clock_time) -> datetime:
    """The first ``run_at`` strictly after ``moment``."""
    candidate = moment.replace(
        hour=run_at.hour, minute=run_at.minute, second=0, microsecond=0
    )
    return candidate if candidate > moment else candidate + timedelta(days=1)


# Updater -----------------------------------------------------------------------


class CatalogueUpdater:
    def __init__(
        self,
        queue: AdditionQueue,
        get_recognizer: Callable[[], FrameRecognizer | None],
        set_recognizer: Callable[[FrameRecognizer], None],
        run_at: clock_time,
        base_dir: Path,
        base_covers: int,
        now: Callable[[], datetime] = datetime.now,
    ) -> None:
        self.queue = queue
        self.run_at = run_at
        self._get = get_recognizer
        self._set = set_recognizer
        self._base_dir = base_dir
        self._base_covers = base_covers
        self._now = now
        self.next_run = next_run_after(now(), run_at)
        self._busy = threading.Lock()
        self._rejected: set[str] = set()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.last_update: UpdateResult | None = None

    @property
    def save_dir(self) -> Path:
        return self.queue.directory / GROWN_INDEX

    def pending(self) -> list[str]:
        """Queued releases the recognizer does not know yet."""
        recognizer = self._get()
        if recognizer is None:
            return []
        return sorted(
            r
            for r in self.queue.queued()
            if not recognizer.knows(r) and r not in self._rejected
        )

    @property
    def updating(self) -> bool:
        return self._busy.locked()

    def run_if_due(self) -> UpdateResult | None:
        """At or after the scheduled time, plan the next day's run and add
        the waiting covers, if any."""
        now = self._now()
        if now < self.next_run:
            return None
        self.next_run = next_run_after(now, self.run_at)
        if not self.pending():
            return None
        return self.update()

    def update(self) -> UpdateResult | None:
        """Add the waiting covers now; ``None`` if an update is running."""
        if not self._busy.acquire(blocking=False):
            return None
        started = time.perf_counter()
        try:
            result = self._update(started)
        except Exception as error:  # Keep serving with the old recognizer.
            logger.exception("Catalogue update failed; the old index stays.")
            result = UpdateResult(_now(), seconds=_since(started), error=str(error))
        finally:
            self._busy.release()
        self.last_update = result
        return result

    def _update(self, started: float) -> UpdateResult:
        recognizer = self._get()
        if recognizer is None:
            return UpdateResult(_now(), error="frame recognition is off")
        index = recognizer.index
        embed = None
        if index.siglip is not None:
            appearance = recognizer.appearance
            if appearance is None:
                return UpdateResult(
                    _now(),
                    covers=len(index),
                    error="the index has SigLIP embeddings but the model is missing",
                )
            embed = lambda image: appearance.embed_many([image])[0]  # noqa: E731
        with self.queue.lock:
            found = describe_datasets(
                [self.queue.directory],
                {e.release_id for e in index.entries} | self._rejected,
                set(),
                embed,
            )
        rejected = [r["release_id"] for r in found.rejected]
        self._rejected.update(rejected)
        if not found.entries:
            return UpdateResult(
                _now(), rejected=rejected, covers=len(index), seconds=_since(started)
            )
        grown = index.extended(
            found.entries,
            found.features,
            found.embeddings if embed is not None else None,
        )
        self._set(recognizer.with_index(grown))
        added = [e.release_id for e in found.entries]
        error = None
        try:
            save_grown_index(grown, self.save_dir, self._base_dir, self._base_covers)
        except OSError as failure:
            logger.exception("Grown index not saved; it is lost at a restart.")
            error = f"not saved: {failure}"
        logger.info(
            "Catalogue updated: +%d covers (%s), %d in total, %.1f s.",
            len(added),
            ", ".join(f"{e.artist} - {e.title}" for e in found.entries),
            len(grown),
            _since(started),
        )
        return UpdateResult(
            _now(),
            added=added,
            rejected=rejected,
            covers=len(grown),
            seconds=_since(started),
            saved=error is None,
            error=error,
        )

    # Background thread -------------------------------------------------------

    def start(self, check_seconds: float = 60) -> None:
        def loop() -> None:
            while not self._stop.wait(check_seconds):
                self.run_if_due()

        self._thread = threading.Thread(
            target=loop, name="catalogue-updater", daemon=True
        )
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=5)


def _now() -> str:
    return datetime.now(UTC).isoformat(timespec="seconds")


def _since(started: float) -> float:
    return round(time.perf_counter() - started, 1)
