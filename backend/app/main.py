"""API entry point."""

import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request

from app.recognition.catalogue import AdditionQueue
from app.recognition.catalogue_routes import (
    CatalogueAdditions,
    discogs_lookup,
    download_cover,
)
from app.recognition.catalogue_routes import router as catalogue_router
from app.recognition.catalogue_updater import CatalogueUpdater
from app.recognition.config import RecognitionSettings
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
    app.state.frame_recognizer = load_frame_recognizer(settings)
    queue = AdditionQueue(settings.additions_dir)
    app.state.catalogue = CatalogueAdditions(queue, discogs_lookup, download_cover)
    app.state.updater = None
    if settings.auto_update_idle_minutes > 0 and app.state.frame_recognizer:
        app.state.updater = CatalogueUpdater(
            queue,
            lambda: getattr(app.state, "frame_recognizer", None),
            lambda recognizer: setattr(app.state, "frame_recognizer", recognizer),
            idle_seconds=settings.auto_update_idle_minutes * 60,
        )
        app.state.updater.start()
    yield
    if app.state.updater is not None:
        app.state.updater.stop()


app = FastAPI(title="JamSCAN API", version="0.1.0", lifespan=lifespan)
app.include_router(recognition_router)
app.include_router(releases_router)
app.include_router(catalogue_router)

QUIET_PATHS = {"/health", "/catalogue/status"}


@app.middleware("http")
async def track_activity(request: Request, call_next):
    """Every request except checks counts as use: the catalogue update waits
    until the server has been idle."""
    updater = getattr(request.app.state, "updater", None)
    if updater is not None and request.url.path not in QUIET_PATHS:
        updater.touch()
    return await call_next(request)


@app.get("/health", tags=["health"])
def health() -> dict[str, str]:
    """Confirm that the backend is running without calling external services."""
    return {"status": "ok"}
