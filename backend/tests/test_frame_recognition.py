"""Whole-frame recognition on synthetic covers placed in synthetic frames."""

from collections.abc import Iterator

import cv2
import numpy as np
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.main import app
from app.recognition.feature_index import FeatureIndex
from app.recognition.frame_recognizer import APPEARANCE, GEOMETRY, FrameRecognizer
from app.recognition.index import ReferenceEntry
from app.recognition.local_features import (
    Features,
    Verification,
    frame_features,
    match,
    reference_features,
)
from tests.recognition_fakes import encode


def textured_cover(seed: int, size: int = 600) -> np.ndarray:
    """Random rectangles, circles and lines: plenty of distinct keypoints."""
    rng = np.random.default_rng(seed)
    image = np.full((size, size, 3), rng.integers(0, 255, 3), np.uint8)
    for _ in range(120):
        colour = tuple(int(c) for c in rng.integers(0, 255, 3))
        x, y = (int(v) for v in rng.integers(0, size, 2))
        r = int(rng.integers(5, 60))
        match_kind = rng.integers(0, 3)
        if match_kind == 0:
            cv2.rectangle(image, (x, y), (x + r, y + r // 2), colour, -1)
        elif match_kind == 1:
            cv2.circle(image, (x, y), r // 2, colour, -1)
        else:
            cv2.line(image, (x, y), (x + r, y - r), colour, 3)
    return image


def low_texture_cover(size: int = 600) -> np.ndarray:
    """Mostly flat dark art with one small detailed motif, like a prism."""
    image = np.full((size, size, 3), 25, np.uint8)
    image[250:350, 250:350] = textured_cover(99, 100)
    return image


def frame_with(
    covers: list[tuple[np.ndarray, np.ndarray]], seed: int = 7
) -> np.ndarray:
    """A 720x960 noisy frame with each cover warped onto its corners."""
    rng = np.random.default_rng(seed)
    frame = cv2.GaussianBlur(rng.integers(60, 200, (960, 720, 3), np.uint8), (0, 0), 3)
    for art, corners in covers:
        h, w = art.shape[:2]
        source = np.float32([[0, 0], [w, 0], [w, h], [0, h]])
        matrix = cv2.getPerspectiveTransform(source, corners.astype(np.float32))
        warped = cv2.warpPerspective(art, matrix, (720, 960))
        mask = cv2.warpPerspective(np.full((h, w), 255, np.uint8), matrix, (720, 960))
        frame[mask > 0] = warped[mask > 0]
    return frame


def entry(release_id: str) -> ReferenceEntry:
    return ReferenceEntry(release_id, "Artist", f"Album {release_id}", 2000)


def index_of(
    arts: dict[str, np.ndarray], siglip: np.ndarray | None = None
) -> FeatureIndex:
    entries = [entry(k) for k in arts]
    features = [
        reference_features(cv2.cvtColor(a, cv2.COLOR_RGB2GRAY)) for a in arts.values()
    ]
    return FeatureIndex(entries, features, siglip)


TILTED = np.float32([[120, 200], [560, 240], [540, 690], [100, 660]])
LEFT = np.float32([[20, 100], [340, 110], [330, 430], [15, 420]])
RIGHT = np.float32([[380, 500], [700, 510], [690, 830], [375, 820]])


def corner_error(found: np.ndarray, expected: np.ndarray) -> float:
    side = np.linalg.norm(expected[1] - expected[0])
    return float(np.linalg.norm(found - expected, axis=1).max() / side)


def recognise(recognizer: FrameRecognizer, frame: np.ndarray):
    return recognizer.recognize(Image.fromarray(frame)).covers


@pytest.fixture(scope="module")
def arts() -> dict[str, np.ndarray]:
    return {str(i): textured_cover(i) for i in range(1, 4)}


def test_finds_a_tilted_cover_with_its_outline(arts) -> None:
    covers = recognise(
        FrameRecognizer(index_of(arts)), frame_with([(arts["2"], TILTED)])
    )

    assert [c.entry.release_id for c in covers] == ["2"]
    assert covers[0].method == GEOMETRY
    assert corner_error(covers[0].quad, TILTED) < 0.03


def test_finds_two_covers_in_one_frame(arts) -> None:
    frame = frame_with([(arts["1"], LEFT), (arts["3"], RIGHT)])

    covers = recognise(FrameRecognizer(index_of(arts)), frame)

    assert {c.entry.release_id for c in covers} == {"1", "3"}


def test_unknown_cover_is_not_reported(arts) -> None:
    frame = frame_with([(textured_cover(42), TILTED)])

    assert recognise(FrameRecognizer(index_of(arts)), frame) == []


def test_empty_frame_is_not_reported(arts) -> None:
    assert recognise(FrameRecognizer(index_of(arts)), frame_with([])) == []


def test_second_photo_of_a_release_is_reported_once(arts) -> None:
    index = FeatureIndex(
        [entry("2"), entry("2")],
        [reference_features(cv2.cvtColor(arts["2"], cv2.COLOR_RGB2GRAY))] * 2,
    )

    covers = recognise(FrameRecognizer(index), frame_with([(arts["2"], TILTED)]))

    assert [c.entry.release_id for c in covers] == ["2"]


def test_index_round_trips_through_disk(arts, tmp_path) -> None:
    index_of(arts, np.eye(3, dtype=np.float32)).save(tmp_path)

    loaded = FeatureIndex.load(tmp_path)

    assert [e.release_id for e in loaded.entries] == ["1", "2", "3"]
    assert loaded.siglip.shape == (3, 3)
    covers = recognise(FrameRecognizer(loaded), frame_with([(arts["2"], TILTED)]))
    assert [c.entry.release_id for c in covers] == ["2"]


def test_two_copies_of_one_album_do_not_cancel_out(arts) -> None:
    frame = frame_with([(arts["1"], LEFT), (arts["1"], RIGHT)])

    covers = recognise(FrameRecognizer(index_of(arts)), frame)

    assert [c.entry.release_id for c in covers] == ["1"]


def test_match_pairs_each_frame_point_with_its_nearest_reference_point() -> None:
    reference = np.eye(4, 128, dtype=np.float32)
    frame = np.eye(4, 128, dtype=np.float32)[[2, 0, 0]]

    ref_idx, frame_idx = match(reference, frame)

    assert ref_idx.tolist() == [2, 0, 0]
    assert frame_idx.tolist() == [0, 1, 2]


class FixedEmbedder:
    """Returns the same vector for every crop."""

    def __init__(self, vector: np.ndarray) -> None:
        self.vector = vector / np.linalg.norm(vector)

    def embed_many(self, images):
        return np.stack([self.vector for _ in images])


LOW_CORNERS = np.float32([[150, 250], [570, 250], [570, 670], [150, 670]])


def low_texture_setup(arts):
    references = {"dark": low_texture_cover(), **arts}
    siglip = np.eye(len(references), 8, dtype=np.float32)
    return index_of(references, siglip), frame_with([(references["dark"], LOW_CORNERS)])


def test_low_texture_cover_needs_the_appearance_check(arts) -> None:
    index, frame = low_texture_setup(arts)

    assert recognise(FrameRecognizer(index), frame) == []


def test_appearance_check_accepts_a_clear_best_album(arts) -> None:
    index, frame = low_texture_setup(arts)
    looks_like_dark = np.eye(1, 8, 0, dtype=np.float32)[0]

    covers = recognise(FrameRecognizer(index, FixedEmbedder(looks_like_dark)), frame)

    assert [(c.entry.release_id, c.method) for c in covers] == [("dark", APPEARANCE)]
    assert corner_error(covers[0].quad, LOW_CORNERS) < 0.1


def test_appearance_check_rejects_an_ambiguous_album(arts) -> None:
    index, frame = low_texture_setup(arts)
    # As close to another album as to the candidate: no clear winner.
    between = (
        np.eye(1, 8, 0, dtype=np.float32)[0] + np.eye(1, 8, 1, dtype=np.float32)[0]
    )

    assert recognise(FrameRecognizer(index, FixedEmbedder(between)), frame) == []


@pytest.fixture
def client(monkeypatch: pytest.MonkeyPatch, arts) -> Iterator[TestClient]:
    monkeypatch.setenv("JAMSCAN_MODEL_PATH", "missing-model.onnx")
    monkeypatch.setenv("JAMSCAN_FEATURE_INDEX_DIR", "missing-index")
    with TestClient(app) as client:
        app.state.frame_recognizer = FrameRecognizer(index_of(arts))
        yield client


def post_scan(client: TestClient, data: bytes):
    return client.post("/scans", files={"image": ("frame.jpg", data, "image/jpeg")})


def test_scan_endpoint_returns_normalised_outlines(client, arts) -> None:
    jpeg = encode(Image.fromarray(frame_with([(arts["2"], TILTED)])))

    response = post_scan(client, jpeg)

    assert response.status_code == 200
    body = response.json()
    assert [c["release_id"] for c in body["covers"]] == ["2"]
    quad = np.array(body["covers"][0]["quad"]) * [720, 960]
    assert corner_error(quad, TILTED) < 0.03
    assert body["covers"][0]["method"] == "geometry"
    assert {"features", "retrieval", "verify"} <= body["timings_ms"].keys()


def test_scan_endpoint_rejects_non_images(client) -> None:
    assert post_scan(client, b"not an image").status_code == 422


def test_scan_endpoint_is_unavailable_without_an_index(client) -> None:
    app.state.frame_recognizer = None

    assert post_scan(client, encode(Image.new("RGB", (64, 64)))).status_code == 503


def test_blank_reference_has_no_features_but_saves(tmp_path) -> None:
    blank = reference_features(np.full((500, 500), 128, np.uint8))
    assert blank.points.shape == (0, 2)

    FeatureIndex([entry("1"), entry("2")], [blank, blank]).save(tmp_path)

    assert len(FeatureIndex.load(tmp_path)) == 2


def test_identical_photos_of_one_release_keep_their_votes(arts) -> None:
    full = reference_features(cv2.cvtColor(arts["2"], cv2.COLOR_RGB2GRAY))
    few = Features(full.points[:400], full.descriptors[:400], full.shape)
    other = reference_features(cv2.cvtColor(arts["1"], cv2.COLOR_RGB2GRAY))
    index = FeatureIndex([entry("2"), entry("2"), entry("1")], [few, few, other])

    covers = recognise(FrameRecognizer(index), frame_with([(arts["2"], TILTED)]))

    assert [c.entry.release_id for c in covers] == ["2"]


def test_outline_is_in_the_pixels_of_a_larger_frame(arts) -> None:
    frame = cv2.resize(frame_with([(arts["2"], TILTED)]), (1440, 1920))

    covers = recognise(FrameRecognizer(index_of(arts)), frame)

    assert corner_error(covers[0].quad, TILTED * 2) < 0.03


def test_very_thin_frame_does_not_crash() -> None:
    features, _ = frame_features(np.zeros((1, 2000), np.uint8))

    assert len(features.points) == 0


def test_saving_without_siglip_removes_old_embeddings(arts, tmp_path) -> None:
    index_of(arts, np.eye(3, dtype=np.float32)).save(tmp_path)
    index_of(arts).save(tmp_path)

    assert FeatureIndex.load(tmp_path).siglip is None


@pytest.mark.parametrize(
    ("inliers", "coverage", "accepted"),
    [
        (79, 0.1, False),  # a label banner or logo shared by other records
        (80, 0.1, True),
        (15, 0.25, True),  # spread over the cover: few inliers are enough
    ],
)
def test_small_matches_need_many_inliers(
    arts, monkeypatch, inliers: int, coverage: float, accepted: bool
) -> None:
    monkeypatch.setattr(
        "app.recognition.frame_recognizer.verify",
        lambda *_: Verification(inliers, TILTED, coverage),
    )
    recognizer = FrameRecognizer(index_of({"1": arts["1"]}))

    covers = recognise(recognizer, frame_with([(arts["1"], TILTED)]))

    assert bool(covers) is accepted
