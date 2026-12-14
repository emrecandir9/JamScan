"""Add queued catalogue covers to the running server while it is idle (S3-06).

Covers verified after failed scans wait in the additions queue
(:class:`app.recognition.catalogue.AdditionQueue`). When the queue has covers
the recognizer does not know yet, and no request has come in for
``idle_seconds``, the updater:

1. describes the new covers (RootSIFT, plus SigLIP when the index has it);
2. builds a new recognizer from the current index plus those covers. The
   current covers' arrays are shared, so only the voting index is built
   again, which takes about 20 s for 5,000 covers;
3. swaps it in. Requests that are running finish on the old recognizer, and
   the next ones use the new one. If anything fails, the old one stays.

Nothing on disk changes. The queue is the source of truth: after a restart,
the server starts from its index files and adds the queue again at the next
idle moment. ``scripts.add_to_feature_index --dataset data/catalogue_additions``
writes the same covers into permanent index files.
"""

import logging
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime

from app.recognition.catalogue import AdditionQueue, describe_datasets
from app.recognition.frame_recognizer import FrameRecognizer

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class UpdateResult:
    finished_at: str
    added: list[str] = field(default_factory=list)
    rejected: list[str] = field(default_factory=list)
    covers: int = 0
    """References in the recognizer after the update."""
    seconds: float = 0.0
    error: str | None = None


class CatalogueUpdater:
    def __init__(
        self,
        queue: AdditionQueue,
        get_recognizer: Callable[[], FrameRecognizer | None],
        set_recognizer: Callable[[FrameRecognizer], None],
        idle_seconds: float,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.queue = queue
        self.idle_seconds = idle_seconds
        self._get = get_recognizer
        self._set = set_recognizer
        self._clock = clock
        self._last_activity = clock()
        self._busy = threading.Lock()
        self._rejected: set[str] = set()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self.last_update: UpdateResult | None = None

    def touch(self) -> None:
        """Record a request: the server is in use."""
        self._last_activity = self._clock()

    def idle_for(self) -> float:
        return self._clock() - self._last_activity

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

    def run_if_idle(self) -> UpdateResult | None:
        """Update when the server has been idle long enough and covers are
        waiting; otherwise do nothing."""
        if self.idle_for() < self.idle_seconds or not self.pending():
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
        )

    # Background thread -------------------------------------------------------

    def start(self, check_seconds: float = 30) -> None:
        def loop() -> None:
            while not self._stop.wait(check_seconds):
                self.run_if_idle()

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
