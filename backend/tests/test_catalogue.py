"""Catalogue expansion (S3-06): appending covers to a feature index, and
covers offered after a failed scan."""

import csv
from collections.abc import Iterator
from pathlib import Path

import cv2
import numpy as np
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.main import app
from app.recognition.catalogue import (
    MIN_COVERAGE,
    MIN_INLIERS,
    STRONG_INLIERS,
    AdditionQueue,
    RawIndex,
    check_cover,
    describe_cover,
    match_photo,
)
from app.recognition.catalogue_access import AdditionsGuard
from app.recognition.catalogue_routes import (
    CatalogueAdditions,
    CoverSource,
    download_cover,
)
from app.recognition.feature_index import FeatureIndex
from app.recognition.frame_recognizer import FrameRecognizer, FrameSettings
from app.recognition.index import IndexLoadError
from app.services.discogs import DiscogsError
from scripts import add_to_feature_index
from tests.recognition_fakes import encode
from tests.test_frame_recognition import (
    LEFT,
    TILTED,
    entry,
    frame_with,
    index_of,
    textured_cover,
)


def pil(art: np.ndarray) -> Image.Image:
    return Image.fromarray(art)


def jpeg(art: np.ndarray) -> bytes:
    ok, data = cv2.imencode(".jpg", cv2.cvtColor(art, cv2.COLOR_RGB2BGR))
    assert ok
    return data.tobytes()


# Index files ---------------------------------------------------------------


def test_appended_index_recognises_new_and_old_covers(tmp_path: Path) -> None:
    old, new = textured_cover(1), textured_cover(2)
    index_of({"1": old}).save(tmp_path / "base")

    raw = RawIndex.load(tmp_path / "base")
    raw.append([entry("2")], [describe_cover(pil(new))], None)
    raw.save(tmp_path / "plus")

    grown = FeatureIndex.load(tmp_path / "plus")
    assert [e.release_id for e in grown.entries] == ["1", "2"]
    recognizer = FrameRecognizer(grown)
    for art, release_id in ((old, "1"), (new, "2")):
        frame = Image.fromarray(frame_with([(art, TILTED)]))
        assert [c.entry.release_id for c in recognizer.recognize(frame).covers] == [
            release_id
        ]
    # The source index is left as it was.
    assert len(FeatureIndex.load(tmp_path / "base")) == 1


def test_append_keeps_siglip_embeddings_in_line(tmp_path: Path) -> None:
    index_of({"1": textured_cover(1)}, siglip=np.eye(1, 4, dtype=np.float32)).save(
        tmp_path / "base"
    )
    raw = RawIndex.load(tmp_path / "base")
    with pytest.raises(ValueError):
        raw.append([entry("2")], [describe_cover(pil(textured_cover(2)))], None)
    raw.append(
        [entry("2")],
        [describe_cover(pil(textured_cover(2)))],
        [np.eye(1, 4, 1, dtype=np.float32)[0]],
    )
    raw.save(tmp_path / "plus")
    assert FeatureIndex.load(tmp_path / "plus").siglip.shape == (2, 4)


def test_raw_index_refuses_a_missing_folder(tmp_path: Path) -> None:
    with pytest.raises(IndexLoadError):
        RawIndex.load(tmp_path / "nothing")


# Cover checks ----------------------------------------------------------------


def test_cover_check_rejects_thumbnails_and_plain_art_and_flags_wide_images() -> None:
    good = pil(textured_cover(3))
    assert check_cover(good, describe_cover(good)).ok

    small = pil(textured_cover(3, size=200))
    assert "too_small" in check_cover(small, describe_cover(small)).problems

    plain = pil(np.full((600, 600, 3), 128, np.uint8))
    assert check_cover(plain, describe_cover(plain)).problems == ("few_keypoints",)

    wide = pil(np.hstack([textured_cover(3), textured_cover(4)]))
    check = check_cover(wide, describe_cover(wide))
    assert check.ok and check.warnings == ("not_square",)


def test_photo_match_accepts_the_cover_and_rejects_another() -> None:
    cover = describe_cover(pil(textured_cover(5)))
    photo = pil(frame_with([(textured_cover(5), TILTED)]))
    found = match_photo(cover, photo)
    assert found is not None and found.inliers >= 15

    other = pil(frame_with([(textured_cover(6), TILTED)]))
    assert match_photo(cover, other) is None


def test_photo_match_uses_the_thresholds_of_a_live_scan() -> None:
    live = FrameSettings()
    assert (MIN_INLIERS, MIN_COVERAGE, STRONG_INLIERS) == (
        live.min_inliers,
        live.min_coverage,
        live.strong_inliers,
    )


# Additions queue ---------------------------------------------------------------


def suggest_with(
    tmp_path: Path,
    art: np.ndarray,
    *,
    cover_url: str | None = "https://i.discogs.com/a.jpg",
) -> tuple[CatalogueAdditions, list[str]]:
    lookups: list[str] = []

    def lookup(release_id: int) -> CoverSource:
        lookups.append(str(release_id))
        return CoverSource("Artist", "New Album", 2001, "77", cover_url)

    additions = CatalogueAdditions(
        AdditionQueue(tmp_path / "additions"), lookup, lambda url: jpeg(art)
    )
    return additions, lookups


def read(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as file:
        return list(csv.DictReader(file))


def test_verified_cover_is_queued_as_a_dataset(tmp_path: Path) -> None:
    additions, _ = suggest_with(tmp_path, textured_cover(7))
    photo = pil(frame_with([(textured_cover(7), LEFT)]))

    result = additions.suggest(42, photo, known=False)

    assert result.status == "queued" and result.inliers >= 15
    folder = tmp_path / "additions"
    assert read(folder / "covers.csv") == [
        {
            "release_id": "42",
            "artist": "Artist",
            "title": "New Album",
            "year": "2001",
            "image": "images/42.jpg",
        }
    ]
    assert read(folder / "sources.csv")[0]["source"] == "scan"
    assert read(folder / "sources.csv")[0]["master_id"] == "77"
    assert (folder / "images" / "42.jpg").read_bytes() == jpeg(textured_cover(7))
    assert additions.suggest(42, photo, known=False).status == "already_queued"


def test_wrong_pick_is_not_queued(tmp_path: Path) -> None:
    additions, _ = suggest_with(tmp_path, textured_cover(8))
    photo = pil(frame_with([(textured_cover(9), LEFT)]))

    assert additions.suggest(42, photo, known=False).status == "not_verified"
    assert not (tmp_path / "additions" / "covers.csv").exists()


def test_known_release_skips_discogs(tmp_path: Path) -> None:
    additions, lookups = suggest_with(tmp_path, textured_cover(8))
    assert additions.suggest(1, pil(textured_cover(8)), known=True).status == (
        "already_known"
    )
    assert lookups == []


def test_unusable_covers_are_reported(tmp_path: Path) -> None:
    plain_art = np.full((600, 600, 3), 30, np.uint8)
    photo = pil(frame_with([(plain_art, LEFT)]))
    missing, _ = suggest_with(tmp_path, textured_cover(8), cover_url=None)
    assert missing.suggest(5, photo, known=False).problems == ("no_image",)

    plain, _ = suggest_with(tmp_path, plain_art)
    result = plain.suggest(5, photo, known=False)
    assert result.status == "no_cover" and "few_keypoints" in result.problems


def test_covers_are_only_downloaded_from_discogs() -> None:
    for url in (
        "http://i.discogs.com/a.jpg",
        "https://example.com/a.jpg",
        "https://discogs.com.evil.net/a.jpg",
    ):
        with pytest.raises(DiscogsError):
            download_cover(url)


# Endpoint ----------------------------------------------------------------------


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> Iterator[TestClient]:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    monkeypatch.setenv("JAMSCAN_ADDITIONS_DIR", str(tmp_path / "server"))
    with TestClient(app) as client:
        app.state.frame_recognizer = FrameRecognizer(index_of({"1": textured_cover(1)}))
        app.state.catalogue, _ = suggest_with(tmp_path, textured_cover(7))
        app.state.additions_guard = AdditionsGuard(KEY)
        yield client


KEY = "test-key"


def post(client: TestClient, release_id: str, photo: bytes, key: str | None = KEY):
    return client.post(
        "/catalogue/additions",
        data={"release_id": release_id},
        files={"image": ("photo.jpg", photo, "image/jpeg")},
        headers={"X-JamScan-Key": key} if key else {},
    )


def test_endpoint_queues_a_verified_cover(client: TestClient) -> None:
    photo = encode(pil(frame_with([(textured_cover(7), TILTED)])))
    response = post(client, "42", photo)
    assert response.status_code == 200
    assert response.json()["status"] == "queued"
    assert post(client, "1", photo).json()["status"] == "already_known"


def test_endpoint_reports_a_photo_of_another_cover(client: TestClient) -> None:
    photo = encode(pil(frame_with([(textured_cover(9), TILTED)])))
    assert post(client, "42", photo).json() == {
        "status": "not_verified",
        "inliers": None,
        "problems": [],
    }


def test_endpoint_rejects_bad_input(client: TestClient) -> None:
    assert post(client, "42", b"not an image").status_code == 422
    assert post(client, "0", encode(pil(textured_cover(7)))).status_code == 422


def test_endpoint_passes_discogs_errors_on(client: TestClient) -> None:
    def lookup(release_id: int) -> CoverSource:
        raise DiscogsError("Discogs release not found", 404)

    app.state.catalogue = CatalogueAdditions(
        app.state.catalogue.queue, lookup, lambda url: b""
    )
    response = post(client, "42", encode(pil(textured_cover(7))))
    assert response.status_code == 404


def test_endpoint_needs_the_feature_index(client: TestClient) -> None:
    app.state.frame_recognizer = None
    assert post(client, "42", encode(pil(textured_cover(7)))).status_code == 503


# Batch script ------------------------------------------------------------------


def write_dataset(folder: Path, arts: dict[str, np.ndarray]) -> None:
    (folder / "images").mkdir(parents=True)
    with (folder / "covers.csv").open("w", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(["release_id", "artist", "title", "year", "image"])
        for release_id, art in arts.items():
            (folder / "images" / f"{release_id}.jpg").write_bytes(jpeg(art))
            writer.writerow(
                [
                    release_id,
                    "Artist",
                    f"Album {release_id}",
                    "",
                    f"images/{release_id}.jpg",
                ]
            )


def test_script_appends_only_new_usable_covers(tmp_path: Path) -> None:
    index_of({"1": textured_cover(1)}).save(tmp_path / "base")
    write_dataset(
        tmp_path / "extra",
        {
            "1": textured_cover(1),  # already indexed
            "2": textured_cover(2),
            "3": np.full((600, 600, 3), 90, np.uint8),  # no keypoints
            "4": textured_cover(4, size=200),  # thumbnail
        },
    )

    code = add_to_feature_index.main(
        [
            "--index",
            str(tmp_path / "base"),
            "--output",
            str(tmp_path / "plus"),
            "--dataset",
            str(tmp_path / "extra"),
            "--siglip",
            str(tmp_path / "no-model.onnx"),
        ]
    )

    assert code == 0
    grown = FeatureIndex.load(tmp_path / "plus")
    assert [e.release_id for e in grown.entries] == ["1", "2"]
    assert grown.entries[1].title == "Album 2"
    rejected = read(tmp_path / "plus" / "rejected.csv")
    assert {r["release_id"]: r["reason"] for r in rejected} == {
        "3": "few_keypoints",
        "4": "too_small",
    }


def test_script_refuses_to_overwrite_its_source(tmp_path: Path) -> None:
    index_of({"1": textured_cover(1)}).save(tmp_path / "base")
    write_dataset(tmp_path / "extra", {"2": textured_cover(2)})
    with pytest.raises(SystemExit):
        add_to_feature_index.main(
            [
                "--index",
                str(tmp_path / "base"),
                "--output",
                str(tmp_path / "base"),
                "--dataset",
                str(tmp_path / "extra"),
            ]
        )
