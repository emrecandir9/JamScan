"""Collecting Discogs photos for the S3-04 evaluation, with a fake Discogs."""

import base64
import io

import httpx
import numpy as np
from PIL import Image

from scripts.collect_eval_photos import (
    collect,
    discogs_file_name,
    in_index,
    index_masters,
    pick_pressing,
    same_picture,
    unknown_masters,
)


def image_uri(file_name: str) -> str:
    encoded = (
        base64.b64encode(f"s3://discogs-database-images/{file_name}".encode())
        .decode()
        .rstrip("=")
    )
    parts = "/".join(encoded[i : i + 16] for i in range(0, len(encoded), 16))
    return f"https://i.discogs.com/sig/rs:fit/g:sm/q:90/h:600/w:600/{parts}.jpeg"


class FakeDiscogs:
    def __init__(self, responses: dict[str, dict]) -> None:
        self.responses = responses
        self.paths: list[str] = []

    def json(self, path: str) -> dict:
        self.paths.append(path)
        key = path.split("?")[0]
        if key not in self.responses:
            request = httpx.Request("GET", f"https://api.discogs.com{key}")
            raise httpx.HTTPStatusError(
                "404", request=request, response=httpx.Response(404, request=request)
            )
        return self.responses[key]

    def download(self, url: str) -> bytes:
        return self.images[url]

    images: dict[str, bytes] = {}


def master(main: int, primary: str) -> dict:
    return {
        "main_release": main,
        "images": [{"type": "primary", "uri": image_uri(primary)}],
    }


def release(primary: str) -> dict:
    return {"images": [{"type": "primary", "uri": image_uri(primary)}]}


def versions(*items: tuple[int, str]) -> dict:
    return {"versions": [{"id": i, "thumb": image_uri(name)} for i, name in items]}


def test_file_name_decodes_discogs_uri() -> None:
    uri = (
        "https://i.discogs.com/M2yc5OJZPdVoDm2_UlRRXuDlDguamLLSdnbziNmZoQI/rs:fit/"
        "g:sm/q:90/h:600/w:600/czM6Ly9kaXNjb2dz/LWRhdGFiYXNlLWlt/YWdlcy9SLTI2MDc0/"
        "MjQtMTYzMDYwMTA4/Ny0xMTk5LmpwZWc.jpeg"
    )
    assert discogs_file_name(uri) == "R-2607424-1630601087-1199.jpeg"


def test_prefers_other_pressing() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-1-a.jpeg"),
            "/masters/9/versions": versions((1, "R-1-a.jpeg"), (2, "R-2-b.jpeg")),
            "/releases/2": release("R-2-b.jpeg"),
        }
    )
    assert pick_pressing(discogs, "9") == ("2", image_uri("R-2-b.jpeg"))


def test_same_file_name_is_dropped() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-1-a.jpeg"),
            # Release 2 reuses the master's picture; release 3 has its own.
            "/masters/9/versions": versions((2, "R-1-a.jpeg"), (3, "R-3-c.jpeg")),
            "/releases/3": release("R-3-c.jpeg"),
        }
    )
    assert pick_pressing(discogs, "9") == ("3", image_uri("R-3-c.jpeg"))

    only_same = FakeDiscogs(
        {
            "/masters/9": master(1, "R-1-a.jpeg"),
            "/masters/9/versions": versions((1, "R-1-a.jpeg"), (2, "R-1-a.jpeg")),
        }
    )
    assert pick_pressing(only_same, "9") is None


def test_unknown_excludes_index_masters_and_titles() -> None:
    results = [
        {"id": 10, "title": "Known Artist - Known Album"},  # same title as the index
        {"id": 11, "title": "Someone - Indexed Master"},  # master in the index
        {"id": 12, "title": "New Band - Fresh Record"},
    ]
    discogs = FakeDiscogs({"/database/search": {"results": results}})
    found = unknown_masters(
        discogs,
        known_masters={"11"},
        known_titles={("known artist", "known album")},
        count=5,
        seed=1,
        genres=("Rock",),
        pages=1,
    )
    assert [m["master_id"] for m in found] == ["12"]
    assert found[0]["artist"] == "New Band" and found[0]["title"] == "Fresh Record"


def jpeg(array: np.ndarray) -> bytes:
    out = io.BytesIO()
    Image.fromarray(array).save(out, "JPEG", quality=90)
    return out.getvalue()


def test_same_picture_spots_a_resized_copy() -> None:
    rng = np.random.default_rng(3)
    art = np.kron(
        rng.integers(0, 255, (12, 12, 3), dtype=np.uint8),
        np.ones((50, 50, 1), np.uint8),
    )
    other = np.kron(
        rng.integers(0, 255, (12, 12, 3), dtype=np.uint8),
        np.ones((50, 50, 1), np.uint8),
    )
    smaller = np.asarray(Image.fromarray(art).resize((450, 450)))
    assert same_picture(jpeg(art), jpeg(smaller))
    assert not same_picture(jpeg(art), jpeg(other))


def test_unknown_excludes_index_titles_written_differently() -> None:
    # Discogs adds "*" or "(2)" to artist names and spellings vary in accents.
    results = [
        {"id": 20, "title": "Rondo' Veneziano* - Odissea Veneziana"},
        {"id": 21, "title": "Nick Rosen (2) - Into The Sky"},
        {"id": 22, "title": "New Band - Fresh Record"},
    ]
    discogs = FakeDiscogs({"/database/search": {"results": results}})
    found = unknown_masters(
        discogs,
        known_masters=set(),
        known_titles={
            ("rondò veneziano", "odissea veneziana"),
            ("nick rosen", "into the sky"),
        },
        count=5,
        seed=1,
        genres=("Rock",),
        pages=1,
    )
    assert [m["master_id"] for m in found] == ["22"]


def test_prefers_other_pressing_when_both_differ() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-9-m.jpeg"),
            "/masters/9/versions": versions((1, "R-1-x.jpeg"), (2, "R-2-y.jpeg")),
            "/releases/1": release("R-1-x.jpeg"),
            "/releases/2": release("R-2-y.jpeg"),
        }
    )
    assert pick_pressing(discogs, "9") == ("2", image_uri("R-2-y.jpeg"))


def test_release_picture_with_reference_file_name_is_skipped() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-9-m.jpeg"),
            # The thumbnail differs, but the release's full picture is the
            # reference itself.
            "/masters/9/versions": versions((2, "R-2-t.jpeg"), (3, "R-3-c.jpeg")),
            "/releases/2": release("R-9-m.jpeg"),
            "/releases/3": release("R-3-c.jpeg"),
        }
    )
    assert pick_pressing(discogs, "9") == ("3", image_uri("R-3-c.jpeg"))


def test_missing_release_tries_the_next_version() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-9-m.jpeg"),
            "/masters/9/versions": versions((2, "R-2-b.jpeg"), (3, "R-3-c.jpeg")),
            "/releases/3": release("R-3-c.jpeg"),
        }
    )
    assert pick_pressing(discogs, "9") == ("3", image_uri("R-3-c.jpeg"))


def test_unknown_spreads_over_genres() -> None:
    page = {"results": [{"id": i, "title": f"Band {i} - Album {i}"} for i in range(50)]}
    discogs = FakeDiscogs({"/database/search": page})
    found = unknown_masters(
        discogs, set(), set(), count=4, seed=1, genres=("Rock", "Jazz"), pages=2
    )
    assert sorted(m["genre"] for m in found) == ["Jazz", "Jazz", "Rock", "Rock"]


def test_in_index_by_master_or_title() -> None:
    masters = {"10"}
    titles = {("rondò veneziano", "odissea veneziana")}
    assert in_index("10", "Anyone", "Anything", masters, titles)
    assert in_index("99", "Rondo' Veneziano*", "Odissea Veneziana", masters, titles)
    assert not in_index("99", "New Band", "Fresh Record", masters, titles)


def test_index_masters_fills_missing_ids() -> None:
    discogs = FakeDiscogs(
        {"/releases/2": {"master_id": 20}, "/releases/3": {"master_id": 0}}
    )
    found = index_masters(discogs, ["1", "2", "3"], {"1": "10"})
    assert found == {"1": "10", "2": "20", "3": ""}
    assert discogs.paths == ["/releases/2", "/releases/3"]


def test_collect_skips_a_failing_album_and_carries_on(tmp_path) -> None:
    good = jpeg(np.full((60, 60, 3), 90, np.uint8))
    discogs = FakeDiscogs(
        {
            # Album 8 has no master on Discogs (404); album 9 works.
            "/masters/9": master(1, "R-9-m.jpeg"),
            "/masters/9/versions": versions((2, "R-2-b.jpeg")),
            "/releases/2": release("R-2-b.jpeg"),
        }
    )
    discogs.images = {image_uri("R-2-b.jpeg"): good, image_uri("R-9-m.jpeg"): b"x"}
    discogs.images[image_uri("R-9-m.jpeg")] = jpeg(
        np.kron(
            np.random.default_rng(1).integers(0, 255, (6, 6, 3), dtype=np.uint8),
            np.ones((10, 10, 1), np.uint8),
        )
    )
    rows: dict = {}
    logs: list[str] = []
    albums = [
        {"master_id": "8", "artist": "A", "title": "Gone"},
        {"master_id": "9", "artist": "B", "title": "Here"},
    ]
    collect(discogs, albums, "unknown", tmp_path, rows, logs.append)
    assert list(rows) == ["unknown-9"]
    assert any("skip" in line and "Gone" in line for line in logs)


def test_index_picture_is_skipped(tmp_path) -> None:
    art = np.kron(
        np.random.default_rng(2).integers(0, 255, (6, 6, 3), dtype=np.uint8),
        np.ones((10, 10, 1), np.uint8),
    )
    other = np.kron(
        np.random.default_rng(3).integers(0, 255, (6, 6, 3), dtype=np.uint8),
        np.ones((10, 10, 1), np.uint8),
    )
    discogs = FakeDiscogs(
        {
            # The master's picture today is not the one the index was built from.
            "/masters/9": master(1, "R-9-m.jpeg"),
            "/masters/9/versions": versions((2, "R-2-b.jpeg"), (3, "R-3-c.jpeg")),
            "/releases/2": release("R-2-b.jpeg"),
            "/releases/3": release("R-3-c.jpeg"),
        }
    )
    discogs.images = {
        image_uri("R-9-m.jpeg"): jpeg(other),
        image_uri("R-2-b.jpeg"): jpeg(art),
        image_uri("R-3-c.jpeg"): jpeg(other[::-1]),
        image_uri("R-5-ref.jpeg"): jpeg(art),
    }
    album = {
        "master_id": "9",
        "release_id": "5",
        "artist": "A",
        "title": "T",
        "cover_url": image_uri("R-5-ref.jpeg"),
    }
    rows: dict = {}
    collect(discogs, [album], "known", tmp_path, rows, lambda _: None)
    # Release 2 is the index picture under another file name; release 3 is new.
    assert rows["known-9"]["image_url"] == image_uri("R-3-c.jpeg")


def test_index_file_name_is_never_picked() -> None:
    discogs = FakeDiscogs(
        {
            "/masters/9": master(1, "R-9-m.jpeg"),
            "/masters/9/versions": versions((2, "R-5-ref.jpeg"), (3, "R-3-c.jpeg")),
            "/releases/2": release("R-5-ref.jpeg"),
            "/releases/3": release("R-3-c.jpeg"),
        }
    )
    picked = pick_pressing(discogs, "9", avoid={"R-5-ref.jpeg"})
    assert picked == ("3", image_uri("R-3-c.jpeg"))
