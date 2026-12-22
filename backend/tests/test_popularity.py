"""S4-01 tests at the release endpoint with offline provider responses."""

from types import SimpleNamespace

import httpx
import pytest
from fastapi.testclient import TestClient

import app.routes as routes
from app.main import app
from app.services.popularity import listener_count


@pytest.fixture
def release(monkeypatch):
    """Keep the real request parsing, iTunes matching and ranking in the test."""
    monkeypatch.setenv("LASTFM_API_KEY", "test-key")
    titles = ["Intro", "First", "Second", "Third", "Unknown"]
    monkeypatch.setattr(
        routes,
        "get_release",
        lambda *_: {
            "artist": "Test Band",
            "title": "Album",
            "tracks": [{"title": title} for title in titles],
        },
    )

    def fetch(lastfm, itunes=None):
        def respond(request):
            if request.url.host == "itunes.apple.com":
                title = request.url.params["term"].removeprefix("Test Band ")
                song = {
                    "kind": "song",
                    "artistName": "Test Band",
                    "trackName": title,
                    "previewUrl": f"https://audio.itunes.apple.com/{title}.m4a",
                    "listenerCount": (itunes or {}).get(title),
                }
                return httpx.Response(
                    200, json={"results": [] if title == "Intro" else [song]}
                )
            assert request.url.host == "ws.audioscrobbler.com"
            assert request.url.params["method"] == "artist.gettoptracks"
            assert request.url.params["artist"] == "Test Band"
            assert request.url.params["api_key"] == "test-key"
            return lastfm()

        # Replace only the route's outbound transport, leaving TestClient intact.
        def provider():
            return httpx.Client(transport=httpx.MockTransport(respond))

        monkeypatch.setattr(routes, "httpx", SimpleNamespace(Client=provider))
        with TestClient(app) as client:
            response = client.get("/releases/123")
        assert response.status_code == 200
        data = response.json()
        assert data["preview_status"] == "available"
        assert data["previews_available"] == 4
        assert [track["title"] for track in data["tracks"]] == titles
        return data["tracks"]

    return fetch


def test_counts_only_for_playable_matches_with_stable_ties(release):
    def row(title, count, artist="Test Band"):
        return {"name": title, "artist": {"name": artist}, "listeners": count}

    def lastfm():
        rows = [
            row("Intro", 99000),
            row("First", "99"),
            row("Second", "100"),
            row(" THIRD ", 100, "test band"),
            row("Unknown", 999, "Different Artist"),
            row("Unknown (Live)", 999),
            row("Unknown", "invalid"),
            None,
        ]
        return httpx.Response(200, json={"toptracks": {"track": rows}})

    tracks = release(lastfm, {"First": 20})
    assert [t["listener_count"] for t in tracks] == [None, 20, 100, 100, None]
    assert [t["popularity_rank"] for t in tracks] == [None, 3, 1, 2, None]


def test_no_extra_request_when_all_counts_are_known(release):
    tracks = release(
        lambda: pytest.fail("unnecessary Last.fm lookup"),
        {"First": 0, "Second": 7, "Third": 12, "Unknown": 1},
    )
    assert [t["popularity_rank"] for t in tracks] == [None, 4, 2, 1, 3]


@pytest.mark.parametrize("failure", ["timeout", "quota", "invalid", "error", "empty"])
def test_lastfm_failure_leaves_previews_unranked(release, failure):
    def lastfm():
        if failure == "timeout":
            raise httpx.ReadTimeout("offline")
        if failure == "quota":
            return httpx.Response(429)
        if failure == "invalid":
            return httpx.Response(200, text="bad json")
        if failure == "error":
            return httpx.Response(200, json={"error": 10})
        return httpx.Response(200, json={"toptracks": {"track": []}})

    tracks = release(lastfm)
    assert all(t["popularity_rank"] is None for t in tracks)
    assert tracks[1]["preview_url"].endswith("First.m4a")


@pytest.mark.parametrize("value", [True, -1, 0.1, "1.5", "-1", "9" * 5000, None])
def test_malformed_count_is_unknown(value):
    assert listener_count(value) is None
