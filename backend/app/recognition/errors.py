"""Structured error responses for recognition endpoints (S3-08)."""

from enum import StrEnum

from fastapi import HTTPException, status
from pydantic import BaseModel


class RecognitionErrorCode(StrEnum):
    """Stable machine-readable recognition error categories."""

    INVALID_REQUEST = "invalid_request"
    INVALID_IMAGE = "invalid_image"
    IMAGE_TOO_LARGE = "image_too_large"
    RECOGNITION_UNAVAILABLE = "recognition_unavailable"
    RATE_LIMITED = "rate_limited"
    RECOGNITION_FAILED = "recognition_failed"


class RecognitionErrorDetail(BaseModel):
    """Information about a recognition request that could not complete."""

    code: RecognitionErrorCode
    message: str
    retryable: bool


class RecognitionErrorResponse(BaseModel):
    """Standard error response returned by recognition endpoints."""

    detail: RecognitionErrorDetail


def recognition_error(
    status_code: int,
    code: RecognitionErrorCode,
    message: str,
    *,
    retryable: bool = False,
    retry_after: int | None = None,
) -> HTTPException:
    """Create a structured HTTP exception for recognition endpoints."""

    detail = RecognitionErrorDetail(
        code=code,
        message=message,
        retryable=retryable,
    )

    headers = None

    if retry_after is not None:
        headers = {"Retry-After": str(max(0, retry_after))}

    return HTTPException(
        status_code=status_code,
        detail=detail.model_dump(mode="json"),
        headers=headers,
    )


def recognition_unavailable() -> HTTPException:
    """The model or reference index is not currently available."""

    return recognition_error(
        status.HTTP_503_SERVICE_UNAVAILABLE,
        RecognitionErrorCode.RECOGNITION_UNAVAILABLE,
        "The recognition service is temporarily unavailable.",
        retryable=True,
    )


def invalid_image() -> HTTPException:
    """The uploaded data could not be decoded as an image."""

    return recognition_error(
        status.HTTP_422_UNPROCESSABLE_CONTENT,
        RecognitionErrorCode.INVALID_IMAGE,
        "The uploaded image could not be processed.",
    )


def image_too_large(max_bytes: int) -> HTTPException:
    """The uploaded image exceeds the configured size limit."""

    return recognition_error(
        status.HTTP_413_CONTENT_TOO_LARGE,
        RecognitionErrorCode.IMAGE_TOO_LARGE,
        f"The image exceeds the maximum upload size of {max_bytes} bytes.",
    )


def recognition_failed() -> HTTPException:
    """An unexpected internal recognition error occurred."""

    return recognition_error(
        status.HTTP_500_INTERNAL_SERVER_ERROR,
        RecognitionErrorCode.RECOGNITION_FAILED,
        "The recognition request could not be completed.",
        retryable=True,
    )


def recognition_rate_limited(retry_after: int) -> HTTPException:
    """The recognition service is temporarily rate limited."""

    return recognition_error(
        status.HTTP_429_TOO_MANY_REQUESTS,
        RecognitionErrorCode.RATE_LIMITED,
        "Too many recognition requests. Please try again later.",
        retryable=True,
        retry_after=retry_after,
    )
