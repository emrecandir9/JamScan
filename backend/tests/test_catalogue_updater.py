"""The automatic catalogue update (S3-06): queued covers join the running
recognizer once the server is idle."""

from collections.abc import Iterator
from pathlib import Path

import numpy as np
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.main import app
from app.recognition.catalogue import Addition, AdditionQueue
from app.recognition.catalogue_updater import CatalogueUpdater
from app.recognition.frame_recognizer import FrameRecognizer
from tests.test_catalogue import jpeg, suggest_with
from tests.test_frame_recognition import (
    TILTED,
    FixedEmbedder,
    frame_with,
    index_of,
    textured_cover,
)

IDLE = 600


class Clock:
    def __init__(self) -> None:
        self.now = 0.0

    def __call__(self) -> float:
        return self.now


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
    tmp_path: Path, recognizer: FrameRecognizer
) -> tuple[CatalogueUpdater, Holder, Clock, AdditionQueue]:
    holder, clock = Holder(recognizer), Clock()
    queue = AdditionQueue(tmp_path / "additions")
    updater = CatalogueUpdater(queue, holder.get, holder.set, IDLE, clock)
    return updater, holder, clock, queue


def test_queued_cover_is_added_once_the_server_is_idle(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, clock, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", jpeg(textured_cover(7)))
    assert found(old, textured_cover(7)) == []
    assert updater.pending() == ["42"]

    clock.now = IDLE - 1
    assert updater.run_if_idle() is None
    updater.touch()  # a request comes in: wait again
    clock.now += IDLE - 1
    assert updater.run_if_idle() is None and holder.recognizer is old

    clock.now += 2
    result = updater.run_if_idle()

    assert result.added == ["42"] and result.covers == 2 and result.error is None
    assert found(holder.recognizer, textured_cover(7)) == ["42"]
    assert found(holder.recognizer, textured_cover(1)) == ["1"]
    assert len(old.index) == 1  # the old recognizer was not changed
    assert updater.pending() == []
    assert updater.run_if_idle() is None  # nothing left to add


def test_unusable_queued_cover_is_tried_once(tmp_path: Path) -> None:
    old = FrameRecognizer(index_of({"1": textured_cover(1)}))
    updater, holder, clock, queue = updater_for(tmp_path, old)
    queue_cover(queue, "42", b"not an image")
    clock.now = IDLE

    result = updater.run_if_idle()

    assert result.rejected == ["42"] and result.added == []
    assert holder.recognizer is old
    assert updater.pending() == []


def test_siglip_embeddings_are_added_with_the_covers(tmp_path: Path) -> None:
    index = index_of({"1": textured_cover(1)}, siglip=np.eye(1, 4, dtype=np.float32))
    embedder = FixedEmbedder(np.eye(1, 4, 2, dtype=np.float32)[0])
    updater, holder, clock, queue = updater_for(
        tmp_path, FrameRecognizer(index, embedder)
    )
    queue_cover(queue, "42", jpeg(textured_cover(7)))

    assert updater.update().added == ["42"]
    grown = holder.recognizer
    assert grown.index.siglip.shape == (2, 4)
    assert grown.index.siglip[1].argmax() == 2
    assert grown.appearance is embedder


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


# Server ------------------------------------------------------------------------


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> Iterator[TestClient]:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    with TestClient(app) as client:
        app.state.frame_recognizer = FrameRecognizer(index_of({"1": textured_cover(1)}))
        app.state.catalogue, _ = suggest_with(tmp_path, textured_cover(7))
        clock = Clock()
        app.state.updater = CatalogueUpdater(
            app.state.catalogue.queue,
            lambda: app.state.frame_recognizer,
            lambda r: setattr(app.state, "frame_recognizer", r),
            IDLE,
            clock,
        )
        yield client
        app.state.updater = None


def test_failed_scan_to_recognised_without_a_restart(client: TestClient) -> None:
    photo = jpeg(frame_with([(textured_cover(7), TILTED)]))
    scan = lambda: client.post(  # noqa: E731
        "/scans", files={"image": ("frame.jpg", photo, "image/jpeg")}
    )
    assert scan().json()["covers"] == []

    added = client.post(
        "/catalogue/additions",
        data={"release_id": "42"},
        files={"image": ("photo.jpg", photo, "image/jpeg")},
    )
    assert added.json()["status"] == "queued"
    status = client.get("/catalogue/status").json()
    assert status["covers"] == 1 and status["waiting"] == ["42"]
    assert status["auto_update"] and status["last_update"] is None

    updater: CatalogueUpdater = app.state.updater
    updater._clock.now += IDLE  # nobody uses the server for 10 minutes
    assert updater.run_if_idle().added == ["42"]

    assert [c["release_id"] for c in scan().json()["covers"]] == ["42"]
    status = client.get("/catalogue/status").json()
    assert status["covers"] == 2 and status["waiting"] == []
    assert status["last_update"]["added"] == ["42"]


def test_requests_count_as_activity_but_status_checks_do_not(
    client: TestClient,
) -> None:
    updater: CatalogueUpdater = app.state.updater
    updater._clock.now = 100
    client.get("/catalogue/status")
    client.get("/health")
    assert updater.idle_for() == 100
    client.post(
        "/scans", files={"image": ("f.jpg", jpeg(textured_cover(3)), "image/jpeg")}
    )
    assert updater.idle_for() == 0
