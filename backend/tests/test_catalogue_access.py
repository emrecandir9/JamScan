"""Who may add covers, how often, and duplicates by Discogs master (S4-06)."""

from collections.abc import Iterator
from pathlib import Path

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient
from PIL import Image

from app.main import app
from app.recognition.catalogue import AdditionQueue
from app.recognition.catalogue_access import AdditionsGuard
from app.recognition.catalogue_routes import (
    CatalogueAdditions,
    CoverSource,
    load_index_masters,
)
from app.recognition.config import parse_update_at
from app.recognition.frame_recognizer import FrameRecognizer
from tests.test_catalogue import jpeg
from tests.test_frame_recognition import LEFT, frame_with, index_of, textured_cover


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def status_of(guard: AdditionsGuard, key: str | None, device: str = "phone") -> int:
    try:
        guard.check(key, device)
    except HTTPException as error:
        return error.status_code
    return 200


# Key and limits -----------------------------------------------------------


def test_without_a_server_key_additions_are_off() -> None:
    assert status_of(AdditionsGuard(None), "anything") == 503
    assert status_of(AdditionsGuard(""), "anything") == 503
    assert not AdditionsGuard(None).enabled


def test_the_key_must_match() -> None:
    guard = AdditionsGuard("secret")
    assert status_of(guard, None) == 401
    assert status_of(guard, "") == 401
    assert status_of(guard, "secreT") == 401
    assert status_of(guard, "secret") == 200


def test_each_device_is_limited_per_hour() -> None:
    clock = Clock()
    guard = AdditionsGuard("k", per_device_per_hour=2, per_day=100, clock=clock)
    assert status_of(guard, "k", "a") == 200
    assert status_of(guard, "k", "a") == 200
    with pytest.raises(HTTPException) as refused:
        guard.check("k", "a")
    assert refused.value.status_code == 429
    assert refused.value.headers["Retry-After"] == "3600"
    assert status_of(guard, "k", "b") == 200  # another device is not affected

    clock.now += 3601
    assert status_of(guard, "k", "a") == 200


def test_the_server_is_limited_per_day() -> None:
    clock = Clock()
    guard = AdditionsGuard("k", per_device_per_hour=100, per_day=3, clock=clock)
    for device in ("a", "b", "c"):
        assert status_of(guard, "k", device) == 200
    assert status_of(guard, "k", "d") == 429
    clock.now += 24 * 3600 + 1
    assert status_of(guard, "k", "d") == 200


def test_refused_requests_are_not_counted() -> None:
    guard = AdditionsGuard("k", per_device_per_hour=1)
    for _ in range(5):
        assert status_of(guard, "wrong", "a") == 401
    assert status_of(guard, "k", "a") == 200


# Settings -----------------------------------------------------------


def test_update_time_setting() -> None:
    assert parse_update_at("04:00").hour == 4
    assert parse_update_at(" 23:30 ").minute == 30
    assert parse_update_at("off") is None
    assert parse_update_at("") is None
    with pytest.raises(ValueError):
        parse_update_at("4am")


def test_index_masters_are_read_from_the_csv(tmp_path: Path) -> None:
    path = tmp_path / "masters.csv"
    path.write_text("release_id,master_id\n1,10\n2,\n3,30\n", encoding="utf-8")
    assert load_index_masters(path) == {"10", "30"}
    assert load_index_masters(tmp_path / "missing.csv") == frozenset()


# Duplicates by master -----------------------------------------------------------


def additions(tmp_path: Path, masters: frozenset[str] = frozenset()):
    def lookup(release_id: int) -> CoverSource:
        return CoverSource(
            "Artist", f"Album {release_id}", 2001, "77", "https://i.discogs.com/a.jpg"
        )

    return CatalogueAdditions(
        AdditionQueue(tmp_path / "queue"),
        lookup,
        lambda url: jpeg(textured_cover(7)),
        masters,
    )


def photo() -> Image.Image:
    return Image.fromarray(frame_with([(textured_cover(7), LEFT)]))


def test_another_pressing_of_an_indexed_album_is_already_known(tmp_path: Path) -> None:
    result = additions(tmp_path, frozenset({"77"})).suggest(42, photo(), known=False)
    assert result.status == "already_known"


def test_another_pressing_of_a_queued_album_is_already_queued(tmp_path: Path) -> None:
    catalogue = additions(tmp_path)
    assert catalogue.suggest(42, photo(), known=False).status == "queued"
    # Release 43 is a different pressing of the same master.
    assert catalogue.suggest(43, photo(), known=False).status == "already_queued"
    assert catalogue.queue.queued() == {"42"}


# Endpoint -----------------------------------------------------------


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> Iterator[TestClient]:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    monkeypatch.setenv("JAMSCAN_ADDITIONS_DIR", str(tmp_path / "server"))
    monkeypatch.delenv("JAMSCAN_ADDITIONS_KEY", raising=False)
    with TestClient(app) as client:
        app.state.frame_recognizer = FrameRecognizer(index_of({"1": textured_cover(1)}))
        app.state.catalogue = additions(tmp_path)
        yield client


def post(client: TestClient, headers: dict[str, str]):
    return client.post(
        "/catalogue/additions",
        data={"release_id": "42"},
        files={
            "image": (
                "photo.jpg",
                jpeg(frame_with([(textured_cover(7), LEFT)])),
                "image/jpeg",
            )
        },
        headers=headers,
    )


def test_server_without_a_key_refuses_additions(client: TestClient) -> None:
    assert not app.state.additions_guard.enabled  # no JAMSCAN_ADDITIONS_KEY
    assert post(client, {"X-JamScan-Key": "guess"}).status_code == 503
    assert client.get("/catalogue/status").json()["additions_enabled"] is False


def test_endpoint_checks_the_key_and_limits_each_device(client: TestClient) -> None:
    app.state.additions_guard = AdditionsGuard("k", per_device_per_hour=1)
    assert post(client, {}).status_code == 401
    assert post(client, {"X-JamScan-Key": "nope"}).status_code == 401

    phone = {"X-JamScan-Key": "k", "X-JamScan-Device": "phone-1"}
    assert post(client, phone).json()["status"] == "queued"
    refused = post(client, phone)
    assert refused.status_code == 429 and int(refused.headers["Retry-After"]) > 0
    other = {"X-JamScan-Key": "k", "X-JamScan-Device": "phone-2"}
    assert post(client, other).json()["status"] == "already_queued"
    assert client.get("/catalogue/status").json()["additions_enabled"] is True


def test_key_from_the_environment_turns_additions_on(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    monkeypatch.setenv("JAMSCAN_ADDITIONS_DIR", str(tmp_path / "server"))
    monkeypatch.setenv("JAMSCAN_ADDITIONS_KEY", "from-env")
    with TestClient(app):
        guard: AdditionsGuard = app.state.additions_guard
        assert guard.enabled
        assert status_of(guard, "from-env") == 200
