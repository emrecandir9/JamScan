"""API entry point."""

import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import replace

from fastapi import FastAPI, Request
from fastapi.exception_handlers import request_validation_exception_handler
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse

from app.recognition.catalogue import AdditionQueue
from app.recognition.catalogue_access import AdditionsGuard
from app.recognition.catalogue_routes import (
    CatalogueAdditions,
    discogs_lookup,
    download_cover,
    load_index_masters,
)
from app.recognition.catalogue_routes import router as catalogue_router
from app.recognition.catalogue_updater import (
    CatalogueUpdater,
    grown_index_dir,
    manifest_count,
)
from app.recognition.config import RecognitionSettings
from app.recognition.errors import (
    RecognitionErrorCode,
    RecognitionErrorDetail,
    RecognitionErrorResponse,
)
from app.recognition.frame_recognizer import load_frame_recognizer
from app.recognition.routes import router as recognition_router
from app.recognition.service import load_recognizer
from app.routes import router as releases_router

# Uvicorn only configures its own loggers; without a handler here, INFO
# messages such as "Recognition ready with N reference covers." are dropped.
_app_logger = logging.getLogger("app")

if not _app_logger.handlers:
    _handler = logging.StreamHandler()
    _handler.setFormatter(logging.Formatter("%(levelname)s:     %(message)s"))
    _app_logger.addHandler(_handler)
    _app_logger.setLevel(logging.INFO)
    _app_logger.propagate = False


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings = RecognitionSettings.from_env()

    app.state.recognition_settings = settings
    app.state.recognizer = load_recognizer(settings)

    # S4-06: covers added at earlier daily updates were saved as a grown copy
    # of the feature index; load it instead of the index it grew from.
    base_dir = settings.feature_index_dir
    grown = grown_index_dir(settings.additions_dir, base_dir)
    if grown is not None:
        _app_logger.info("Loading the grown feature index in %s.", grown)
    app.state.frame_recognizer = load_frame_recognizer(
        replace(settings, feature_index_dir=grown) if grown else settings
    )

    # S3-06 and S4-06: covers offered after failed scans, checked and queued.
    queue = AdditionQueue(settings.additions_dir)
    app.state.catalogue = CatalogueAdditions(
        queue,
        discogs_lookup,
        download_cover,
        load_index_masters(settings.index_masters),
    )
    app.state.additions_guard = AdditionsGuard(
        settings.additions_key,
        per_device_per_hour=settings.additions_per_device_per_hour,
        per_day=settings.additions_per_day,
    )
    if not app.state.additions_guard.enabled:
        _app_logger.info(
            "Catalogue additions are off: JAMSCAN_ADDITIONS_KEY is not set."
        )

    app.state.updater = None
    if settings.catalogue_update_at is not None and app.state.frame_recognizer:
        app.state.updater = CatalogueUpdater(
            queue,
            lambda: getattr(app.state, "frame_recognizer", None),
            lambda recognizer: setattr(app.state, "frame_recognizer", recognizer),
            run_at=settings.catalogue_update_at,
            base_dir=base_dir,
            base_covers=manifest_count(base_dir) or 0,
        )
        app.state.updater.start()
        _app_logger.info(
            "Catalogue update every day at %s (next %s).",
            settings.catalogue_update_at.strftime("%H:%M"),
            app.state.updater.next_run.isoformat(timespec="minutes"),
        )

    yield

    if app.state.updater is not None:
        app.state.updater.stop()


app = FastAPI(
    title="JamSCAN API",
    version="0.1.0",
    lifespan=lifespan,
)

app.include_router(recognition_router)
app.include_router(releases_router)
app.include_router(catalogue_router)


# S3-08: consistent recognition request validation errors.
@app.exception_handler(RequestValidationError)
async def recognition_validation_exception_handler(
    request: Request,
    exc: RequestValidationError,
):
    """Return structured validation errors for recognition endpoints."""
    route = request.scope.get("route")
    path = getattr(route, "path", request.url.path)

    if path.rstrip("/") in {"/recognitions", "/scans"}:
        error = RecognitionErrorResponse(
            detail=RecognitionErrorDetail(
                code=RecognitionErrorCode.INVALID_REQUEST,
                message=(
                    "The recognition request is missing or contains invalid fields."
                ),
                retryable=False,
            )
        )

        return JSONResponse(
            status_code=422,
            content=error.model_dump(mode="json"),
        )

    # Preserve FastAPI's standard validation responses for all other
    # endpoints, including metadata search and catalogue management.
    return await request_validation_exception_handler(request, exc)


@app.get("/health", tags=["health"])
def health() -> dict[str, str]:
    """Confirm that the backend is running without calling external services."""
    return {"status": "ok"}
