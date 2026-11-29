import httpx

from scripts.fetch_master_covers import (
    SOURCE_COLUMNS,
    DiscogsClient,
    fetch_all,
    find_cover,
    write_csv,
)

API = "https://api.discogs.com"


def client_for(routes: dict[str, object], calls: list[str]) -> DiscogsClient:
    def respond(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        calls.append(url)
        body = routes.get(url)
        if body is None:
            return httpx.Response(404)
        if isinstance(body, bytes):
            return httpx.Response(200, content=body)
        return httpx.Response(200, json=body)

    http = httpx.Client(transport=httpx.MockTransport(respond))
    return DiscogsClient(http, "token", sleep=lambda _: None, interval=0)


def image(kind: str, name: str) -> dict:
    return {"type": kind, "uri": f"https://i.discogs.com/{name}.jpg"}


def test_master_primary_image_is_preferred() -> None:
    calls: list[str] = []
    discogs = client_for(
        {
            f"{API}/masters/9": {
                "images": [image("secondary", "back"), image("primary", "front")]
            }
        },
        calls,
    )

    found = find_cover(discogs, "1", "9")

    assert (found.source, found.image_url) == (
        "master",
        "https://i.discogs.com/front.jpg",
    )
    assert calls == [f"{API}/masters/9"]  # No release request needed.


def test_missing_master_id_is_read_from_the_release() -> None:
    calls: list[str] = []
    discogs = client_for(
        {
            f"{API}/releases/1": {"master_id": 9, "images": [image("primary", "r")]},
            f"{API}/masters/9": {"images": [image("primary", "m")]},
        },
        calls,
    )

    found = find_cover(discogs, "1", "")

    assert (found.master_id, found.source) == ("9", "master")


def test_release_without_master_uses_its_own_primary_image() -> None:
    calls: list[str] = []
    discogs = client_for(
        {
            f"{API}/releases/1": {
                "master_id": 0,
                "images": [image("secondary", "label"), image("primary", "front")],
            }
        },
        calls,
    )

    found = find_cover(discogs, "1", "")

    assert (found.source, found.image_url) == (
        "release",
        "https://i.discogs.com/front.jpg",
    )


def test_fetch_all_downloads_and_resumes(tmp_path) -> None:
    calls: list[str] = []
    discogs = client_for(
        {
            f"{API}/masters/9": {"images": [image("primary", "front")]},
            "https://i.discogs.com/front.jpg": b"jpeg-bytes",
        },
        calls,
    )
    reference = [{"release_id": "1", "artist": "A", "title": "T", "year": "1999"}]

    covers, sources, failed = fetch_all(
        discogs, reference, {"1": "9"}, tmp_path, log=lambda _: None
    )

    assert failed == 0
    assert (tmp_path / "images" / "1.jpg").read_bytes() == b"jpeg-bytes"
    assert covers[0]["image"] == "images/1.jpg"
    assert sources[0]["source"] == "master"

    # A second run with the saved sources.csv makes no requests.
    write_csv(tmp_path / "sources.csv", SOURCE_COLUMNS, sources)
    calls.clear()
    fetch_all(discogs, reference, {"1": "9"}, tmp_path, log=lambda _: None)
    assert calls == []


def test_fetch_all_reports_albums_without_any_image(tmp_path) -> None:
    calls: list[str] = []
    discogs = client_for({f"{API}/releases/1": {"images": []}}, calls)
    reference = [{"release_id": "1", "artist": "A", "title": "T", "year": ""}]

    covers, _, failed = fetch_all(discogs, reference, {}, tmp_path, log=lambda _: None)

    assert covers == []
    assert failed == 1
