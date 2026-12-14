"""HTTP API for album-cover recognition."""

import logging
from typing import Annotated

from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile
from pydantic import BaseModel

from app.recognition.errors import (
    RecognitionErrorResponse,
    image_too_large,
    invalid_image,
    recognition_failed,
    recognition_unavailable,
)
from app.recognition.frame_recognizer import FrameRecognizer, FrameResult
from app.recognition.matcher import Decision
from app.recognition.preprocess import InvalidImageError, load_image
from app.recognition.service import RecognitionResult, Recognizer

logger = logging.getLogger(__name__)

router = APIRouter(tags=["recognition"])


RECOGNITION_ERROR_RESPONSES = {
    413: {
        "model": RecognitionErrorResponse,
        "description": "Image exceeds the maximum upload size.",
    },
    422: {
        "model": RecognitionErrorResponse,
        "description": "Invalid image or recognition request.",
    },
    429: {
        "model": RecognitionErrorResponse,
        "description": "Recognition request rate limited.",
    },
    500: {
        "model": RecognitionErrorResponse,
        "description": "Unexpected recognition processing failure.",
    },
    503: {
        "model": RecognitionErrorResponse,
        "description": "Recognition service unavailable.",
    },
}


class CandidateOut(BaseModel):
    release_id: str
    artist: str
    title: str
    year: int | None
    score: float


class QualityOut(BaseModel):
    sharpness: float
    brightness: float


class RecognitionOut(BaseModel):
    decision: Decision
    candidates: list[CandidateOut]
    quality: QualityOut
    model_id: str
    timings_ms: dict[str, float]


class FoundCoverOut(BaseModel):
    release_id: str
    artist: str
    title: str
    year: int | None
    quad: list[list[float]]
    """Corners of the cover art (top-left, top-right, bottom-right,
    bottom-left) as [x, y] fractions of the image width and height.

    Corners may fall outside 0-1 when the cover is cut by the frame edge.
    """

    method: str
    """Geometry or appearance-based recognition."""

    score: float


class ScanOut(BaseModel):
    covers: list[FoundCoverOut]
    timings_ms: dict[str, float]


def get_recognizer(request: Request) -> Recognizer:
    recognizer: Recognizer | None = getattr(
        request.app.state,
        "recognizer",
        None,
    )

    if recognizer is None:
        logger.warning("Recognition requested without an available model or index.")
        raise recognition_unavailable()

    return recognizer


def get_frame_recognizer(request: Request) -> FrameRecognizer:
    recognizer: FrameRecognizer | None = getattr(
        request.app.state,
        "frame_recognizer",
        None,
    )

    if recognizer is None:
        logger.warning("Frame recognition requested without an available index.")
        raise recognition_unavailable()

    return recognizer


def read_image_upload(request: Request, image: UploadFile) -> bytes:
    """Read an uploaded image while enforcing the configured size limit."""

    limit = request.app.state.recognition_settings.max_upload_bytes

    data = image.file.read(limit + 1)

    if len(data) > limit:
        raise image_too_large(limit)

    if not data:
        raise invalid_image()

    return data


@router.post(
    "/recognitions",
    responses=RECOGNITION_ERROR_RESPONSES,
)
def recognize(
    request: Request,
    image: Annotated[
        UploadFile,
        File(description="Album-cover photo (JPEG/PNG)"),
    ],
    skip_quality_check: Annotated[bool, Form()] = False,
) -> RecognitionOut:
    """Identify an album cover and return ranked candidates.

    The decision is match, needs_review, no_match or poor_quality.
    Recognition failures are returned separately as HTTP errors.
    """

    recognizer = get_recognizer(request)

    try:
        data = read_image_upload(request, image)

        result = recognizer.recognize(
            data,
            skip_quality_check=skip_quality_check,
        )

        return _to_response(result, recognizer.model_id)

    except InvalidImageError as error:
        raise invalid_image() from error

    except HTTPException:
        raise

    except Exception as error:
        logger.exception("Unexpected album recognition failure.")
        raise recognition_failed() from error


def _to_response(
    result: RecognitionResult,
    model_id: str,
) -> RecognitionOut:
    return RecognitionOut(
        decision=result.decision,
        candidates=[
            CandidateOut(
                release_id=c.entry.release_id,
                artist=c.entry.artist,
                title=c.entry.title,
                year=c.entry.year,
                score=round(max(c.score, 0.0), 4),
            )
            for c in result.candidates
        ],
        quality=QualityOut(
            sharpness=round(result.quality.sharpness, 1),
            brightness=round(result.quality.brightness, 1),
        ),
        model_id=model_id,
        timings_ms=result.timings_ms,
    )


@router.post(
    "/scans",
    responses=RECOGNITION_ERROR_RESPONSES,
)
def scan(
    request: Request,
    image: Annotated[
        UploadFile,
        File(description="Whole camera frame (JPEG/PNG)"),
    ],
) -> ScanOut:
    """Find every known cover in a camera frame, with its outline.

    Send the whole upright frame (about 960 px on the longer side).
    Covers that are not in the index are not reported.
    An empty covers list is a valid recognition result, not an error.
    """

    recognizer = get_frame_recognizer(request)

    try:
        data = read_image_upload(request, image)

        frame = load_image(data)

        result = recognizer.recognize(frame)

        return _to_scan(
            result,
            frame.width,
            frame.height,
        )

    except InvalidImageError as error:
        raise invalid_image() from error

    except HTTPException:
        raise

    except Exception as error:
        logger.exception("Unexpected frame recognition failure.")
        raise recognition_failed() from error


def _to_scan(
    result: FrameResult,
    width: int,
    height: int,
) -> ScanOut:
    return ScanOut(
        covers=[
            FoundCoverOut(
                release_id=c.entry.release_id,
                artist=c.entry.artist,
                title=c.entry.title,
                year=c.entry.year,
                quad=[
                    [
                        round(float(x) / width, 4),
                        round(float(y) / height, 4),
                    ]
                    for x, y in c.quad
                ],
                method=c.method,
                score=round(float(c.score), 4),
            )
            for c in result.covers
        ],
        timings_ms=result.timings_ms,
    )
