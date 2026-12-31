"""``POST /recommendations``: albums from the catalogue for the user (S4-02).

The library lives on the phone, so the app sends it with each request: the
release IDs of its collection and wishlist, with the artist, genres and
styles it has stored. Albums in the catalogue use the catalogue's own
metadata. See :mod:`app.recommendations` for the score.
"""

from typing import Annotated

from fastapi import APIRouter, HTTPException, Request, status
from pydantic import BaseModel, Field

from app.recommendations import Catalogue, LibraryAlbum

router = APIRouter(tags=["recommendations"])

MAX_LIBRARY = 5000


class LibraryAlbumIn(BaseModel):
    release_id: Annotated[str, Field(min_length=1, max_length=32)]
    title: Annotated[str, Field(max_length=300)] = ""
    artist: Annotated[str, Field(max_length=300)] = ""
    genres: Annotated[
        list[Annotated[str, Field(max_length=80)]], Field(max_length=20)
    ] = []
    styles: Annotated[
        list[Annotated[str, Field(max_length=80)]], Field(max_length=40)
    ] = []


class RecommendationsIn(BaseModel):
    library: Annotated[list[LibraryAlbumIn], Field(max_length=MAX_LIBRARY)]
    """The user's collection and wishlist."""
    limit: Annotated[int, Field(ge=1, le=50)] = 20


class BecauseOut(BaseModel):
    release_id: str
    title: str


class RecommendationOut(BaseModel):
    release_id: str
    master_id: str | None
    artist: str
    title: str
    year: int | None
    cover_url: str | None
    genres: list[str]
    styles: list[str]
    score: float
    reason: str
    """For example "More by Fleetwood Mac" or "Same style as Rumours (Soft Rock)"."""
    because: BecauseOut
    """The library album that counted most."""
    shared_artist: bool
    shared_styles: list[str]
    shared_genres: list[str]


class RecommendationsOut(BaseModel):
    recommendations: list[RecommendationOut]
    """Best first; empty for an empty library or when nothing is shared."""
    catalogue_size: int


def get_catalogue(request: Request) -> Catalogue:
    catalogue: Catalogue | None = getattr(request.app.state, "recommender", None)
    if catalogue is None:
        raise HTTPException(
            status.HTTP_503_SERVICE_UNAVAILABLE,
            "Recommendations are not configured: the catalogue metadata is missing.",
        )
    return catalogue


@router.post("/recommendations")
def recommendations(request: Request, body: RecommendationsIn) -> RecommendationsOut:
    """Catalogue albums the user does not have, ranked by what they share
    with the user's collection and wishlist, each with a short reason."""
    catalogue = get_catalogue(request)
    library = [
        LibraryAlbum(
            i.release_id.strip(),
            i.title.strip(),
            i.artist.strip(),
            frozenset(g.strip() for g in i.genres if g.strip()),
            frozenset(s.strip() for s in i.styles if s.strip()),
        )
        for i in body.library
    ]
    found = catalogue.recommend(library, body.limit)
    return RecommendationsOut(
        recommendations=[
            RecommendationOut(
                release_id=r.album.release_id,
                master_id=r.album.master_id or None,
                artist=r.album.artist,
                title=r.album.title,
                year=r.album.year,
                cover_url=r.album.cover_url,
                genres=sorted(r.album.genres),
                styles=sorted(r.album.styles),
                score=r.score,
                reason=r.reason,
                because=BecauseOut(
                    release_id=r.because.release_id, title=r.because.title
                ),
                shared_artist=r.shared_artist,
                shared_styles=list(r.shared_styles),
                shared_genres=list(r.shared_genres),
            )
            for r in found
        ],
        catalogue_size=len(catalogue),
    )
