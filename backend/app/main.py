"""API entry point."""

import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import FastAPI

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
    yield


app = FastAPI(title="JamSCAN API", version="0.1.0", lifespan=lifespan)
app.include_router(recognition_router)
app.include_router(releases_router)


@app.get("/health", tags=["health"])
def health() -> dict[str, str]:
    """Confirm that the backend is running without calling external services."""
    return {"status": "ok"}
