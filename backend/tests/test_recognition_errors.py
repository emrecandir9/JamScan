"""Regression tests for the S3-08 recognition error contract."""

from collections.abc import Iterator
from dataclasses import replace
from unittest.mock import Mock

import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.recognition.config import RecognitionSettings
from app.recognition.errors import (
    RecognitionErrorCode,
    recognition_rate_limited,
)
from app.recognition.frame_recognizer import FrameResult
from app.recognition.preprocess import InvalidImageError
from tests.recognition_fakes import fake_recognizer, striped_jpeg


ENDPOINTS = ["/recognitions", "/scans"]


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch) -> Iterator[TestClient]:
    """Run endpoint tests without loading the real recognition resources."""

    monkeypatch.setenv(
        "JAMSCAN_MODEL_PATH",
        "missing-test-model.onnx",
    )

    monkeypatch.setenv(
        "JAMSCAN_FEATURE_INDEX_DIR",
        "missing-test-feature-index",
    )

    monkeypatch.setenv(
        "JAMSCAN_SIGLIP_PATH",
        "missing-test-siglip.onnx",
    )

    monkeypatch.setenv(
        "JAMSCAN_INDEX_DIR",
        "missing-test-index",
    )

    with TestClient(app) as test_client:
        app.state.recognizer = fake_recognizer()

        frame_recognizer = Mock()
        frame_recognizer.recognize.return_value = FrameResult(
            covers=[],
            timings_ms={},
        )

        app.state.frame_recognizer = frame_recognizer

        yield test_client


def upload(
    client: TestClient,
    endpoint: str,
    data: bytes,
):
    return client.post(
        endpoint,
        files={
            "image": (
                "cover.jpg",
                data,
                "image/jpeg",
            )
        },
    )


def assert_error(
    response,
    status_code: int,
    code: RecognitionErrorCode,
    *,
    retryable: bool,
) -> None:
    assert response.status_code == status_code

    body = response.json()

    assert "detail" in body

    detail = body["detail"]

    assert detail["code"] == code.value
    assert detail["retryable"] is retryable
    assert isinstance(detail["message"], str)
    assert detail["message"]


@pytest.mark.parametrize("endpoint", ENDPOINTS)
def test_missing_image_is_an_invalid_request(
    client: TestClient,
    endpoint: str,
) -> None:
    response = client.post(endpoint)

    assert_error(
        response,
        422,
        RecognitionErrorCode.INVALID_REQUEST,
        retryable=False,
    )


@pytest.mark.parametrize("endpoint", ENDPOINTS)
def test_empty_image_is_rejected(
    client: TestClient,
    endpoint: str,
) -> None:
    response = upload(client, endpoint, b"")

    assert_error(
        response,
        422,
        RecognitionErrorCode.INVALID_IMAGE,
        retryable=False,
    )


@pytest.mark.parametrize("endpoint", ENDPOINTS)
def test_invalid_image_is_rejected(
    client: TestClient,
    endpoint: str,
) -> None:
    response = upload(
        client,
        endpoint,
        b"this is not an image",
    )

    assert_error(
        response,
        422,
        RecognitionErrorCode.INVALID_IMAGE,
        retryable=False,
    )


@pytest.mark.parametrize("endpoint", ENDPOINTS)
def test_oversized_image_is_rejected(
    client: TestClient,
    endpoint: str,
) -> None:
    app.state.recognition_settings = replace(
        RecognitionSettings(),
        max_upload_bytes=100,
    )

    response = upload(
        client,
        endpoint,
        b"x" * 101,
    )

    assert_error(
        response,
        413,
        RecognitionErrorCode.IMAGE_TOO_LARGE,
        retryable=False,
    )


@pytest.mark.parametrize(
    ("endpoint", "state_attribute"),
    [
        ("/recognitions", "recognizer"),
        ("/scans", "frame_recognizer"),
    ],
)
def test_unavailable_recognition_is_not_no_match(
    client: TestClient,
    endpoint: str,
    state_attribute: str,
) -> None:
    setattr(app.state, state_attribute, None)

    response = upload(
        client,
        endpoint,
        striped_jpeg((200, 10, 10)),
    )

    assert_error(
        response,
        503,
        RecognitionErrorCode.RECOGNITION_UNAVAILABLE,
        retryable=True,
    )

    body = response.json()

    assert "decision" not in body
    assert "covers" not in body


@pytest.mark.parametrize(
    ("endpoint", "state_attribute"),
    [
        ("/recognitions", "recognizer"),
        ("/scans", "frame_recognizer"),
    ],
)
def test_unexpected_processing_failure_is_structured(
    client: TestClient,
    endpoint: str,
    state_attribute: str,
) -> None:
    broken_recognizer = Mock()

    broken_recognizer.recognize.side_effect = RuntimeError(
        "Internal diagnostic information must not be exposed"
    )

    setattr(
        app.state,
        state_attribute,
        broken_recognizer,
    )

    response = upload(
        client,
        endpoint,
        striped_jpeg((200, 10, 10)),
    )

    assert_error(
        response,
        500,
        RecognitionErrorCode.RECOGNITION_FAILED,
        retryable=True,
    )

    assert "Internal diagnostic information" not in response.text


def test_recognizer_image_error_is_structured(
    client: TestClient,
) -> None:
    recognizer = Mock()

    recognizer.recognize.side_effect = InvalidImageError("Invalid image data")

    app.state.recognizer = recognizer

    response = upload(
        client,
        "/recognitions",
        striped_jpeg((200, 10, 10)),
    )

    assert_error(
        response,
        422,
        RecognitionErrorCode.INVALID_IMAGE,
        retryable=False,
    )


def test_frame_no_match_remains_a_successful_response(
    client: TestClient,
) -> None:
    response = upload(
        client,
        "/scans",
        striped_jpeg((200, 10, 10)),
    )

    assert response.status_code == 200
    assert response.json()["covers"] == []
    assert "detail" not in response.json()


def test_album_no_match_remains_a_successful_response(
    client: TestClient,
) -> None:
    response = upload(
        client,
        "/recognitions",
        striped_jpeg((160, 160, 160)),
    )

    assert response.status_code == 200
    assert response.json()["decision"] == "no_match"
    assert response.json()["candidates"] == []
    assert "detail" not in response.json()


def test_service_recovers_after_recognizer_is_restored(
    client: TestClient,
) -> None:
    recognizer = app.state.recognizer
    app.state.recognizer = None

    image = striped_jpeg((200, 10, 10))

    failed = upload(
        client,
        "/recognitions",
        image,
    )

    assert_error(
        failed,
        503,
        RecognitionErrorCode.RECOGNITION_UNAVAILABLE,
        retryable=True,
    )

    app.state.recognizer = recognizer

    recovered = upload(
        client,
        "/recognitions",
        image,
    )

    assert recovered.status_code == 200
    assert recovered.json()["decision"] == "match"


def test_rate_limit_error_preserves_retry_after() -> None:
    error = recognition_rate_limited(retry_after=10)

    assert error.status_code == 429
    assert error.headers == {"Retry-After": "10"}

    assert error.detail["code"] == "rate_limited"
    assert error.detail["retryable"] is True


def test_health_endpoint_is_unchanged(
    client: TestClient,
) -> None:
    response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {"status": "ok"}
