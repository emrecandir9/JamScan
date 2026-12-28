"""``POST /catalogue/additions``: offer a cover after a failed scan (S3-06).

When a photo is not recognised, the user finds the album by manual search.
The app then sends the photo with the picked release. The release's Discogs
cover is downloaded and must be found in the photo with the same geometry
check as a live scan; only then is it queued (see
:class:`app.recognition.catalogue.AdditionQueue`). The check stops a wrong
pick, or a photo of something else, from adding a wrong cover.

Recognition picks up queued covers after ``scripts.add_to_feature_index``
and a restart on the new index; nothing changes while the server runs.
"""

import logging
import os
from collections.abc import Callable
from dataclasses import dataclass
from typing import Annotated, Literal
from urllib.parse import urlsplit

import httpx
from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile, status
from PIL import Image
from pydantic import BaseModel

from app.recognition.catalogue import (
    Addition,
    AdditionQueue,
    check_cover,
    describe_cover,
    match_photo,
)
from app.recognition.preprocess import InvalidImageError, load_image
from app.recognition.routes import get_frame_recognizer
from app.services.discogs import USER_AGENT, DiscogsError, get_release

logger = logging.getLogger(__name__)

router = APIRouter(tags=["catalogue"])

MAX_COVER_BYTES = 10 * 1024 * 1024

Status = Literal[
    "queued", "already_known", "already_queued", "no_cover", "not_verified"
]


@dataclass(frozen=True)
class CoverSource:
    artist: str
    title: str
    year: int | None
    master_id: str
    cover_url: str | None


@dataclass(frozen=True)
class SuggestResult:
    status: Status
    inliers: int | None = None
    problems: tuple[str, ...] = ()


class CatalogueAdditions:
    """Checks a suggested cover against the user's photo and queues it."""

    def __init__(
        self,
        queue: AdditionQueue,
        lookup: Callable[[int], CoverSource],
        download: Callable[[str], bytes],
    ) -> None:
        self.queue = queue
        self._lookup = lookup
        self._download = download

    def suggest(
        self, release_id: int, photo: Image.Image, known: bool
    ) -> SuggestResult:
        key = str(release_id)
        if known:
            return SuggestResult("already_known")
        if key in self.queue.queued():
            return SuggestResult("already_queued")
        source = self._lookup(release_id)
        if not source.cover_url:
            return SuggestResult("no_cover", problems=("no_image",))
        data = self._download(source.cover_url)
        try:
            cover = load_image(data)
        except InvalidImageError:
            return SuggestResult("no_cover", problems=("unreadable",))
        features = describe_cover(cover)
        check = check_cover(cover, features)
        if not check.ok:
            return SuggestResult("no_cover", problems=check.problems)
        found = match_photo(features, photo)
        if found is None:
            return SuggestResult("not_verified")
        added = self.queue.add(
            Addition(
                release_id=key,
                artist=source.artist,
                title=source.title,
                year=source.year,
                master_id=source.master_id,
                image_url=source.cover_url,
                image=data,
                inliers=found.inliers,
                coverage=found.coverage,
                warnings=check.warnings,
            )
        )
        logger.info("Catalogue addition %s: %s inliers", key, found.inliers)
        return SuggestResult(
            "queued" if added else "already_queued", inliers=found.inliers
        )


def discogs_lookup(release_id: int) -> CoverSource:
    """Artist, title, year and cover (master's first) of a Discogs release."""
    with httpx.Client() as client:
        album = get_release(client, release_id, os.getenv("DISCOGS_TOKEN", "").strip())
    return CoverSource(
        artist=album["artist"],
        title=album["title"],
        year=album["year"],
        master_id=str(album.get("master_id") or ""),
        cover_url=album["cover_url"],
    )


def download_cover(url: str) -> bytes:
    """Cover bytes from Discogs' image host, at most 10 MB."""
    host = urlsplit(url).hostname or ""
    if urlsplit(url).scheme != "https" or not (
        host == "discogs.com" or host.endswith(".discogs.com")
    ):
        raise DiscogsError("Cover image is not hosted by Discogs")
    try:
        with (
            httpx.Client() as client,
            client.stream(
                "GET", url, headers={"User-Agent": USER_AGENT}, timeout=15
            ) as response,
        ):
            if response.status_code != 200:
                raise DiscogsError("Cover image could not be downloaded")
            data = bytearray()
            for chunk in response.iter_bytes():
                data += chunk
                if len(data) > MAX_COVER_BYTES:
                    raise DiscogsError("Cover image is too large")
            return bytes(data)
    except httpx.HTTPError as error:
        raise DiscogsError("Cover image could not be downloaded") from error


class AdditionOut(BaseModel):
    status: Status
    """``queued``: verified, recognised after the next index update.
    ``already_known``: the index has this release. ``already_queued``.
    ``no_cover``: Discogs has no usable cover (see ``problems``).
    ``not_verified``: the cover was not found in the photo."""
    inliers: int | None = None
    problems: list[str] = []


def get_catalogue(request: Request) -> CatalogueAdditions:
    catalogue: CatalogueAdditions | None = getattr(request.app.state, "catalogue", None)
    if catalogue is None:
        raise HTTPException(
            status.HTTP_503_SERVICE_UNAVAILABLE, "Catalogue additions are off."
        )
    return catalogue


class LastUpdateOut(BaseModel):
    finished_at: str
    added: list[str]
    rejected: list[str]
    covers: int
    seconds: float
    error: str | None


class CatalogueStatusOut(BaseModel):
    covers: int
    """Reference covers the server recognises now."""
    queued: int
    """Covers ever queued after failed scans."""
    waiting: list[str]
    """Queued releases not recognised yet."""
    auto_update: bool
    idle_seconds: float | None
    """Seconds since the last request (status checks do not count)."""
    update_after_idle_seconds: float | None
    updating: bool
    last_update: LastUpdateOut | None


@router.get("/catalogue/status")
def catalogue_status(request: Request) -> CatalogueStatusOut:
    """What the catalogue holds, and the automatic update's state."""
    recognizer = get_frame_recognizer(request)
    catalogue = get_catalogue(request)
    updater = getattr(request.app.state, "updater", None)
    queued = catalogue.queue.queued()
    last = updater.last_update if updater is not None else None
    return CatalogueStatusOut(
        covers=recognizer.index_size,
        queued=len(queued),
        waiting=sorted(r for r in queued if not recognizer.knows(r)),
        auto_update=updater is not None,
        idle_seconds=round(updater.idle_for(), 1) if updater else None,
        update_after_idle_seconds=updater.idle_seconds if updater else None,
        updating=updater.updating if updater else False,
        last_update=LastUpdateOut(**vars(last)) if last else None,
    )


@router.post("/catalogue/additions")
def suggest_addition(
    request: Request,
    release_id: Annotated[int, Form(gt=0)],
    image: Annotated[UploadFile, File(description="The photo that was not recognised")],
) -> AdditionOut:
    """Offer the cover of ``release_id`` for recognition, with the photo of
    it that was not recognised."""
    recognizer = get_frame_recognizer(request)
    catalogue = get_catalogue(request)
    limit = request.app.state.recognition_settings.max_upload_bytes
    data = image.file.read(limit + 1)
    if len(data) > limit:
        raise HTTPException(
            status.HTTP_413_CONTENT_TOO_LARGE, "The image is larger than 10 MB."
        )
    try:
        photo = load_image(data)
    except InvalidImageError as error:
        raise HTTPException(
            status.HTTP_422_UNPROCESSABLE_CONTENT, str(error)
        ) from error
    try:
        result = catalogue.suggest(
            release_id, photo, known=recognizer.knows(str(release_id))
        )
    except DiscogsError as error:
        raise HTTPException(error.status_code, str(error)) from error
    return AdditionOut(
        status=result.status, inliers=result.inliers, problems=list(result.problems)
    )
