"""The daily catalogue update (S3-06, S4-06): queued covers join the
running recognizer at a set time and are saved, so they survive a restart."""

import json
from collections.abc import Iterator
from datetime import datetime
from datetime import time as clock_time
from pathlib import Path

import numpy as np
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.main import app
from app.recognition.catalogue import Addition, AdditionQueue
from app.recognition.catalogue_access import AdditionsGuard
from app.recognition.catalogue_updater import (
    BASED_ON_FILE,
    CatalogueUpdater,
    grown_index_dir,
    next_run_after,
    save_grown_index,
)
from app.recognition.feature_index import FeatureIndex
from app.recognition.frame_recognizer import FrameRecognizer
from tests.test_catalogue import jpeg, suggest_with
from tests.test_frame_recognition import (
    TILTED,
    FixedEmbedder,
    frame_with,
    index_of,
    textured_cover,
)

FOUR_AM = clock_time(4, 0)


class Now:
    """A settable wall clock."""

    def __init__(self, moment: datetime) -> None:
        self.moment = moment

    def __call__(self) -> datetime:
        return self.moment


class Holder:
    """Stands in for ``app.state.frame_recognizer``."""

    def __init__(self, recognizer: FrameRecognizer) -> None:
        self.recognizer = recognizer

    def get(self) -> FrameRecognizer:
        return self.recognizer

    def set(self, recognizer: FrameRecognizer) -> None:
        self.recognizer = recognizer


def queue_cover(queue: AdditionQueue, release_id: str, image: bytes) -> None:
    queue.add(
        Addition(
            release_id, "Artist", f"Album {release_id}", 2022, "", "", image, 50, 0.8
        )
    )


def found(recognizer: FrameRecognizer, art: np.ndarray) -> list[str]:
    frame = Image.fromarray(frame_with([(art, TILTED)]))
    return [c.entry.release_id for c in recognizer.recognize(frame).covers]


def updater_for(
    tmp_path: Path,
    recognizer: FrameRecognizer,
    start: datetime = datetime(2027, 1, 5, 10, 0),
):
    holder, now = Holder(recognizer), Now(start)
    queue = AdditionQueue(tmp_path / "additions")
    base = tmp_path / "base"
    recognizer.index.save(base)
    updater = CatalogueUpdater(
        queue, holder.get, holder.set, FOUR_AM, base, len(recognizer.index), now
    )
    return updater, holder, now, queue


# Schedule -----------------------------------------------------------


def test_next_run_is_the_next_four_am() -> None:
    assert next_run_after(datetime(2027, 1, 5, 10, 0), FOUR_AM) == datetime(
        2027, 1, 6, 4, 0
    )
    assert next_run_after(datetime(2027, 1, 5, 3, 59), FOUR_AM) == datetime(
        2027, 1, 5, 4, 0
    )
    assert next_run_after(datetime(2027, 1, 5, 4, 0), FOUR_AM) == datetime(
        2027, 1, 6, 4, 0
    )


def test_queued_cover_is_added_at_four_am_not_before(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, now, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", jpeg(textured_cover(7)))
    assert updater.pending() == ["42"]

    now.moment = datetime(2027, 1, 6, 3, 59)  # the evening and night pass
    assert updater.run_if_due() is None and holder.recognizer is old

    now.moment = datetime(2027, 1, 6, 4, 0, 30)
    result = updater.run_if_due()

    assert result.added == ["42"] and result.covers == 2 and result.saved
    assert result.error is None
    assert found(holder.recognizer, textured_cover(7)) == ["42"]
    assert found(holder.recognizer, textured_cover(1)) == ["1"]
    assert len(old.index) == 1  # the old recognizer was not changed
    assert updater.next_run == datetime(2027, 1, 7, 4, 0)
    assert updater.run_if_due() is None  # once a day


def test_a_day_without_new_covers_does_nothing(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, now, _ = updater_for(tmp_path, old)
    now.moment = datetime(2027, 1, 6, 4, 1)
    assert updater.run_if_due() is None
    assert updater.last_update is None and holder.recognizer is old
    assert not updater.save_dir.exists()
    assert updater.next_run == datetime(2027, 1, 7, 4, 0)


def test_unusable_queued_cover_is_tried_once(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, _, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", b"not an image")

    result = updater.update()

    assert result.rejected == ["42"] and result.added == []
    assert holder.recognizer is old
    assert updater.pending() == []


def test_siglip_embeddings_are_added_with_the_covers(tmp_path: Path) -> None:
    index = index_of({"1": textured_cover(1)}, siglip=np.eye(1, 4, dtype=np.float32))
    embedder = FixedEmbedder(np.eye(1, 4, 2, dtype=np.float32)[0])
    updater, holder, _, queue = updater_for(tmp_path, FrameRecognizer(index, embedder))
    queue_cover(queue, "42", jpeg(textured_cover(7)))

    assert updater.update().added == ["42"]
    grown = holder.recognizer
    assert grown.index.siglip.shape == (2, 4)
    assert grown.index.siglip[1].argmax() == 2
    assert grown.appearance is embedder
    saved = FeatureIndex.load(updater.save_dir)
    assert saved.siglip.shape == (2, 4)


def test_missing_siglip_model_keeps_the_old_recognizer(tmp_path: Path) -> None:
    index = index_of({"1": textured_cover(1)}, siglip=np.eye(1, 4, dtype=np.float32))
    old = FrameRecognizer(index)  # no embedder
    updater, holder, _, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", jpeg(textured_cover(7)))

    result = updater.update()

    assert "SigLIP" in result.error and holder.recognizer is old


def test_a_failed_update_keeps_the_old_recognizer(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, _, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", jpeg(textured_cover(7)))

    def broken(recognizer: FrameRecognizer) -> None:
        raise MemoryError("no room")

    updater._set = broken
    result = updater.update()

    assert result.error == "no room" and holder.recognizer is old
    assert updater.last_update is result and not updater.updating


# Saved index -----------------------------------------------------------


def test_grown_index_is_saved_next_to_the_queue(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, _, _, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", jpeg(textured_cover(7)))
    updater.update()

    saved = grown_index_dir(queue.directory, tmp_path / "base")
    assert saved == queue.directory / "feature_index"
    assert [e.release_id for e in FeatureIndex.load(saved).entries] == ["1", "42"]
    based_on = json.loads((saved / BASED_ON_FILE).read_text(encoding="utf-8"))
    assert based_on["base_covers"] == 1
    assert not (queue.directory / "feature_index.new").exists()
    assert not (queue.directory / "feature_index.old").exists()

    # A second update replaces the saved copy.
    queue_cover(queue, "43", jpeg(textured_cover(8)))
    updater.update()
    assert len(FeatureIndex.load(saved)) == 3


def test_saved_index_is_ignored_when_the_base_index_changes(tmp_path: Path) -> None:
    base = tmp_path / "base"
    index_of({"1": textured_cover(1)}).save(base)
    grown = index_of({"1": textured_cover(1), "42": textured_cover(7)})
    save_grown_index(grown, tmp_path / "q" / "feature_index", base, 1)
    assert grown_index_dir(tmp_path / "q", base) is not None

    # Another index, or a new release with more covers, in its place.
    assert grown_index_dir(tmp_path / "q", tmp_path / "other") is None
    index_of({"1": textured_cover(1), "2": textured_cover(2)}).save(base)
    assert grown_index_dir(tmp_path / "q", base) is None
    assert grown_index_dir(tmp_path / "nothing", base) is None


@pytest.fixture
def served(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> Iterator[Path]:
    """A server on a small base index, with additions in ``tmp_path/q``."""
    base = tmp_path / "base"
    index_of({"1": textured_cover(1)}).save(base)
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", str(base))
    monkeypatch.setenv("JAMSCAN_SIGLIP_PATH", "missing-siglip.onnx")
    monkeypatch.setenv("JAMSCAN_ADDITIONS_DIR", str(tmp_path / "q"))
    monkeypatch.setenv("JAMSCAN_CATALOGUE_UPDATE_AT", "04:00")
    yield base


def test_added_covers_survive_a_restart(served: Path, tmp_path: Path) -> None:
    photo = jpeg(frame_with([(textured_cover(7), TILTED)]))

    def scan(client: TestClient) -> list[str]:
        response = client.post(
            "/scans", files={"image": ("frame.jpg", photo, "image/jpeg")}
        )
        return [c["release_id"] for c in response.json()["covers"]]

    with TestClient(app) as client:
        assert scan(client) == []
        app.state.catalogue, _ = suggest_with(tmp_path, textured_cover(7))
        app.state.catalogue.queue = AdditionQueue(tmp_path / "q")
        app.state.updater.queue = app.state.catalogue.queue
        app.state.additions_guard = AdditionsGuard("k")
        added = client.post(
            "/catalogue/additions",
            data={"release_id": "42"},
            files={"image": ("photo.jpg", photo, "image/jpeg")},
            headers={"X-JamScan-Key": "k"},
        )
        assert added.json()["status"] == "queued"
        status = client.get("/catalogue/status").json()
        assert status["update_at"] == "04:00" and status["waiting"] == ["42"]

        assert app.state.updater.update().saved  # what 04:00 does
        assert scan(client) == ["42"]

    with TestClient(app) as client:  # the server restarts
        assert app.state.frame_recognizer.index_size == 2
        assert scan(client) == ["42"]
        assert client.get("/catalogue/status").json()["waiting"] == []


def test_update_time_off_disables_the_updater(
    served: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("JAMSCAN_CATALOGUE_UPDATE_AT", "off")
    with TestClient(app) as client:
        assert app.state.updater is None
        status = client.get("/catalogue/status").json()
        assert status["update_at"] is None and status["next_update"] is None
