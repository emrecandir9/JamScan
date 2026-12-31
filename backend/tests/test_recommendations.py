"""Album recommendations from the catalogue (S4-02)."""

import csv
from collections.abc import Iterator
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

from app.main import app
from app.recommendations import (
    Catalogue,
    CatalogueAlbum,
    CatalogueError,
    LibraryAlbum,
    artist_key,
    load_catalogue,
)
from scripts import fetch_catalogue_metadata as fetch


def album(
    release_id: str,
    artist: str,
    title: str,
    genres: str = "Rock",
    styles: str = "",
    master_id: str = "",
    have: int = 0,
) -> CatalogueAlbum:
    return CatalogueAlbum(
        release_id,
        master_id or f"m{release_id}",
        artist,
        title,
        1977,
        frozenset(g for g in genres.split(";") if g),
        frozenset(s for s in styles.split(";") if s),
        f"https://i.discogs.com/{release_id}.jpg",
        have,
    )


CATALOGUE = Catalogue(
    [
        album("1", "Fleetwood Mac", "Rumours", styles="Soft Rock;Pop Rock"),
        album("2", "Fleetwood Mac", "Tusk", styles="Pop Rock"),
        album("3", "Fleetwood Mac", "Tango In The Night", styles="Pop Rock"),
        album("4", "Fleetwood Mac", "Mirage", styles="Pop Rock"),
        album("5", "Eagles", "Hotel California", styles="Soft Rock;Pop Rock", have=900),
        album("6", "Carole King", "Tapestry", styles="Soft Rock", have=100),
        album("7", "Can", "Tago Mago", styles="Krautrock"),
        album("8", "Neu!", "Neu!", styles="Krautrock"),
        album("9", "Queen", "A Night At The Opera", styles="Pop Rock;Glam"),
        album("10", "Miles Davis", "Kind Of Blue", genres="Jazz", styles="Modal"),
        album("11", "John Coltrane", "Blue Train", genres="Jazz", styles="Hard Bop"),
        album("12", "Rumours Reissue", "Rumours", styles="Soft Rock", master_id="m1"),
    ]
)


def recommend(*items: LibraryAlbum, limit: int = 20) -> list:
    return CATALOGUE.recommend(items, limit)


def ids(found: list) -> list[str]:
    return [r.album.release_id for r in found]


RUMOURS = LibraryAlbum("1", "Rumours")


def test_an_empty_library_gets_nothing() -> None:
    assert recommend() == []


def test_owned_albums_and_other_pressings_are_left_out() -> None:
    found = ids(recommend(RUMOURS))
    assert "1" not in found
    assert "12" not in found  # same master as Rumours


def test_more_by_the_same_artist_comes_first_with_a_reason() -> None:
    found = recommend(RUMOURS)
    assert found[0].album.artist == "Fleetwood Mac"
    assert found[0].reason == "More by Fleetwood Mac"
    assert found[0].shared_artist and found[0].because.release_id == "1"


def test_at_most_two_albums_per_artist() -> None:
    found = recommend(RUMOURS)
    assert sum(r.album.artist == "Fleetwood Mac" for r in found) == 2


def test_rare_shared_styles_count_more_than_common_ones() -> None:
    # Hotel California shares Soft Rock and Pop Rock with Rumours; Queen
    # only the common Pop Rock.
    found = ids(recommend(RUMOURS))
    assert found.index("5") < found.index("9")


def test_style_reason_names_the_library_album() -> None:
    found = {r.album.release_id: r for r in recommend(RUMOURS)}
    assert found["6"].reason == "Same style as Rumours (Soft Rock)"
    assert found["6"].shared_styles == ("Soft Rock",)


def test_ties_go_to_the_more_collected_album() -> None:
    found = ids(recommend(LibraryAlbum("x", "Mine", styles=frozenset({"Soft Rock"}))))
    assert found.index("5") < found.index("6")


def test_albums_outside_the_catalogue_use_what_the_app_sends() -> None:
    mine = LibraryAlbum(
        "999", "Future Days", "Can", frozenset({"Rock"}), frozenset({"Krautrock"})
    )
    found = recommend(mine)
    assert ids(found)[:2] == ["7", "8"]
    assert found[0].reason == "More by Can"
    assert found[1].reason == "Same style as Future Days (Krautrock)"


def test_nothing_in_common_gives_nothing() -> None:
    jazz = Catalogue([album("10", "Miles Davis", "Kind Of Blue", "Jazz", "Modal")])
    assert jazz.recommend([LibraryAlbum("x", "Pop", genres=frozenset({"Pop"}))]) == []


def test_genre_only_matches_say_so() -> None:
    found = recommend(LibraryAlbum("x", "A Jazz Record", genres=frozenset({"Jazz"})))
    assert set(ids(found)) == {"10", "11"}
    assert found[0].reason.startswith("Same genre as A Jazz Record (Jazz")


def test_limit_is_respected() -> None:
    assert len(recommend(RUMOURS, limit=3)) == 3


def test_artist_names_are_compared_loosely() -> None:
    assert artist_key("The Beatles") == artist_key("beatles")
    assert artist_key("Prince (2)") == artist_key("Prince")
    assert artist_key("Fela Ransome-Kuti*") == artist_key("fela ransome-kuti")


# Loading -----------------------------------------------------------


def write(path: Path, header: list[str], rows: list[list[str]]) -> Path:
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(header)
        writer.writerows(rows)
    return path


def metadata_file(tmp_path: Path) -> Path:
    return write(
        tmp_path / "meta.csv",
        list(fetch.COLUMNS),
        [
            [
                "1",
                "m1",
                "Fleetwood Mac",
                "Rumours",
                "1977",
                "Rock",
                "Soft Rock;Pop Rock",
                "",
            ],
            [
                "5",
                "m5",
                "Eagles",
                "Hotel California",
                "",
                "Rock",
                "Soft Rock",
                "https://x/5.jpg",
            ],
        ],
    )


def test_catalogue_loads_from_csv_with_popularity(tmp_path: Path) -> None:
    albums = write(
        tmp_path / "list.csv",
        ["artist", "title", "release_id", "have"],
        [["Eagles", "HC", "5", "77"]],
    )
    catalogue = load_catalogue(metadata_file(tmp_path), albums)
    hotel = catalogue.get("5")
    assert len(catalogue) == 2 and hotel.have == 77 and hotel.year is None
    assert catalogue.get("1").styles == {"Soft Rock", "Pop Rock"}
    assert catalogue.get("1").cover_url is None


def test_missing_metadata_is_an_error(tmp_path: Path) -> None:
    with pytest.raises(CatalogueError):
        load_catalogue(tmp_path / "missing.csv", tmp_path / "missing.csv")


# Endpoint -----------------------------------------------------------


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> Iterator[TestClient]:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    monkeypatch.setenv("JAMSCAN_CATALOGUE_METADATA", str(metadata_file(tmp_path)))
    with TestClient(app) as client:
        yield client


def test_endpoint_recommends_with_reasons(client: TestClient) -> None:
    response = client.post(
        "/recommendations",
        json={"library": [{"release_id": "1", "title": "Rumours"}], "limit": 5},
    )
    assert response.status_code == 200
    body = response.json()
    assert body["catalogue_size"] == 2
    [hotel] = body["recommendations"]
    assert hotel["release_id"] == "5" and hotel["title"] == "Hotel California"
    assert hotel["reason"] == "Same style as Rumours (Soft Rock)"
    assert hotel["because"] == {"release_id": "1", "title": "Rumours"}
    assert hotel["cover_url"] == "https://x/5.jpg"


def test_endpoint_accepts_an_empty_library(client: TestClient) -> None:
    body = client.post("/recommendations", json={"library": []}).json()
    assert body["recommendations"] == []


def test_endpoint_validates_input(client: TestClient) -> None:
    assert client.post("/recommendations", json={}).status_code == 422
    assert (
        client.post("/recommendations", json={"library": [], "limit": 0}).status_code
        == 422
    )
    assert (
        client.post(
            "/recommendations", json={"library": [{"release_id": ""}]}
        ).status_code
        == 422
    )


def test_endpoint_without_metadata_is_unavailable(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    monkeypatch.setenv("JAMSCAN_CATALOGUE_METADATA", str(tmp_path / "none.csv"))
    with TestClient(app) as client:
        assert client.post("/recommendations", json={"library": []}).status_code == 503


# Fetch script -----------------------------------------------------------


class FakeDiscogs:
    def __init__(self, pages: dict[str, dict]) -> None:
        self.pages = pages
        self.requests: list[str] = []

    def json(self, path: str) -> dict:
        self.requests.append(path)
        if path not in self.pages:
            request = httpx.Request("GET", f"https://api.discogs.com{path}")
            raise httpx.HTTPStatusError(
                "404", request=request, response=httpx.Response(404, request=request)
            )
        return self.pages[path]


ALBUMS = [
    {
        "release_id": "1",
        "master_id": "10",
        "artist": "Fleetwood Mac",
        "title": "Rumours",
        "year": "",
    },
    {
        "release_id": "2",
        "master_id": "",
        "artist": "Can",
        "title": "Tago Mago",
        "year": "1971",
    },
    {
        "release_id": "3",
        "master_id": "30",
        "artist": "X",
        "title": "No Styles",
        "year": "",
    },
]
PAGES = {
    "/masters/10": {
        "year": 1977,
        "genres": ["Rock"],
        "styles": ["Soft Rock", "Pop Rock"],
        "images": [{"type": "primary", "uri": "https://i.discogs.com/r.jpg"}],
    },
    "/releases/2": {"master_id": 20, "genres": ["Rock"], "styles": ["Krautrock"]},
    "/masters/30": {"year": 1990, "genres": ["Pop"]},
    "/releases/3": {"genres": ["Pop", "Electronic"], "styles": ["Synth-pop"]},
}


def test_fetch_writes_one_row_per_album_and_resumes(tmp_path: Path) -> None:
    output = tmp_path / "meta.csv"
    discogs = FakeDiscogs(PAGES)
    assert fetch.fetch_all(discogs, ALBUMS[:2], output, log=lambda m: None) == (2, 0)
    rows = {r["release_id"]: r for r in fetch.read_csv(output)}
    assert rows["1"]["styles"] == "Soft Rock;Pop Rock" and rows["1"]["year"] == "1977"
    assert rows["1"]["cover_url"] == "https://i.discogs.com/r.jpg"
    assert rows["2"]["master_id"] == "20" and rows["2"]["year"] == "1971"

    discogs.requests.clear()
    assert fetch.fetch_all(discogs, ALBUMS, output, log=lambda m: None) == (1, 0)
    assert discogs.requests == ["/masters/30"]  # only the new album


def test_rows_without_styles_get_the_release_styles(tmp_path: Path) -> None:
    output = tmp_path / "meta.csv"
    discogs = FakeDiscogs(PAGES)
    fetch.fetch_all(discogs, ALBUMS, output, log=lambda m: None)
    assert fetch.fill_gaps(discogs, output, log=lambda m: None) == 1
    row = {r["release_id"]: r for r in fetch.read_csv(output)}["3"]
    assert row["styles"] == "Synth-pop"
    assert row["genres"] == "Electronic;Pop"
    assert row["year"] == "1990"  # the master's year is kept


def test_a_failing_album_is_skipped_and_retried_later(tmp_path: Path) -> None:
    output = tmp_path / "meta.csv"
    broken = {k: v for k, v in PAGES.items() if k != "/releases/2"}
    assert fetch.fetch_all(
        FakeDiscogs(broken), ALBUMS[1:2], output, log=lambda m: None
    ) == (0, 1)
    assert fetch.fetch_all(
        FakeDiscogs(PAGES), ALBUMS[1:2], output, log=lambda m: None
    ) == (1, 0)
