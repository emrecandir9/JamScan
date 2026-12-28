"""Scoring whole-frame recognition for S3-04, on synthetic covers and frames."""

import numpy as np
import pytest
from PIL import Image

from app.recognition.frame_recognizer import FrameRecognizer, FrameSettings
from scripts.evaluate_frames import (
    Truth,
    by_group,
    latency,
    prepare,
    ranked_albums,
    score,
    summarise,
    sweep,
)
from tests.recognition_fakes import encode
from tests.test_frame_recognition import (
    LEFT,
    RIGHT,
    TILTED,
    frame_with,
    index_of,
    textured_cover,
)


@pytest.fixture(scope="module")
def arts() -> dict[str, np.ndarray]:
    return {str(i): textured_cover(i) for i in range(1, 4)}


@pytest.fixture(scope="module")
def index(arts):
    return index_of(arts)


def image(frame: np.ndarray) -> Image.Image:
    return Image.fromarray(frame)


def test_prepare_matches_scans_path() -> None:
    wide = Image.new("RGB", (2000, 1000), (200, 30, 30))
    assert prepare(encode(wide)).size == (960, 480)

    small = Image.new("RGB", (600, 600))
    assert prepare(encode(small)).size == (600, 600)

    # Stored sideways with EXIF orientation 6 (rotate 90° clockwise to view).
    sideways = Image.new("RGB", (300, 200))
    exif = sideways.getexif()
    exif[0x0112] = 6
    data = encode_with_exif(sideways, exif)
    upright = prepare(data)
    assert upright.size == (200, 300)
    assert upright.mode == "RGB"


def encode_with_exif(img: Image.Image, exif) -> bytes:
    from io import BytesIO

    out = BytesIO()
    img.save(out, "JPEG", exif=exif.tobytes())
    return out.getvalue()


def test_known_cover_is_top1_and_top5(arts, index) -> None:
    row = score(
        FrameRecognizer(index),
        index,
        image(frame_with([(arts["2"], TILTED)])),
        Truth("2", "", "known"),
        masters={},
    )
    assert row["top1"] and row["top5"]
    assert row["wrong"] == []
    assert row["total_ms"] > 0
    assert row["scores"][0] >= 15
    assert 0.1 < row["areas"][0] < 0.5  # the TILTED outline in a 720x960 frame


def test_master_id_counts_as_correct(arts, index) -> None:
    row = score(
        FrameRecognizer(index),
        index,
        image(frame_with([(arts["2"], TILTED)])),
        Truth("77", "9", "known"),
        masters={"2": "9"},
    )
    assert row["top1"] and row["top5"]
    assert row["wrong"] == []


def test_extra_cover_is_listed_as_wrong(arts, index) -> None:
    row = score(
        FrameRecognizer(index),
        index,
        image(frame_with([(arts["1"], LEFT), (arts["3"], RIGHT)])),
        Truth("1", "", "known"),
        masters={},
    )
    assert row["top1"]
    assert row["wrong"] == ["3"]


def test_unknown_rejected_when_nothing_accepted(index) -> None:
    row = score(
        FrameRecognizer(index),
        index,
        image(frame_with([(textured_cover(42), TILTED)])),
        Truth("500", "50", "unknown"),
        masters={},
    )
    assert row["rejected"]
    assert row["wrong"] == []


def test_summary_counts() -> None:
    rows = [
        {"top1": True, "top5": True, "wrong": [], "rejected": False, "total_ms": 100.0},
        {
            "top1": False,
            "top5": True,
            "wrong": ["8"],
            "rejected": False,
            "total_ms": 300.0,
        },
        {
            "top1": False,
            "top5": False,
            "wrong": [],
            "rejected": True,
            "total_ms": 200.0,
        },
        {"top1": True, "top5": True, "wrong": [], "rejected": False, "total_ms": 400.0},
    ]
    summary = summarise(rows)
    assert summary["n"] == 4
    assert summary["top1"] == 0.5
    assert summary["top5"] == 0.75
    assert summary["false_match_photos"] == 1
    assert summary["rejected"] == 0.25
    assert summary["latency_ms"]["median"] == 250.0
    assert summary["latency_ms"]["p90"] == pytest.approx(370.0)


def test_sweep_applies_each_setting(arts, index) -> None:
    images = [image(frame_with([(arts["2"], TILTED)]))]
    truths = [Truth("2", "", "known")]
    results = sweep(
        index,
        None,
        images,
        truths,
        masters={},
        grid=[{"min_inliers": 15}, {"min_inliers": 10**6}],
    )
    assert [r["settings"]["min_inliers"] for r in results] == [15, 10**6]
    assert results[0]["sets"]["known"]["top1"] == 1.0
    assert results[1]["sets"]["known"]["top1"] == 0.0
    assert FrameSettings().min_inliers == 15  # defaults untouched


def test_cmyk_jpeg_is_prepared_as_rgb() -> None:
    cmyk = Image.new("CMYK", (1200, 900), (0, 200, 200, 0))
    prepared = prepare(encode(cmyk))
    assert prepared.mode == "RGB"
    assert prepared.size == (960, 720)


def test_ranked_albums_lists_accepted_first_then_distinct_candidates() -> None:
    ranked = ranked_albums(["5"], ["1", "1", "2", "5", "3", "4", "6"])
    assert ranked == ["5", "1", "2", "3", "4", "6"]


def test_unknown_truth_never_counts_as_correct(arts, index) -> None:
    row = score(
        FrameRecognizer(index),
        index,
        image(frame_with([(arts["2"], TILTED)])),
        Truth("2", "9", "unknown"),
        masters={"2": "9"},
    )
    assert not row["top1"]
    assert row["wrong"] == ["2"]


def test_adjusted_groups_leave_out_other_edition_art() -> None:
    rows = [
        {"top1": True, "top5": True, "wrong": [], "rejected": False, "total_ms": 1.0},
        {"top1": False, "top5": False, "wrong": [], "rejected": True, "total_ms": 1.0},
    ]
    truths = [
        Truth("1", "", "known", "photo"),
        Truth("2", "", "known", "photo", note="other edition art"),
    ]
    assert by_group(rows, truths)["known/photo"]["n"] == 2
    adjusted = by_group(rows, truths, skip_note="other edition art")
    assert adjusted["known/photo"]["n"] == 1
    assert adjusted["known/photo"]["top1"] == 1.0


def test_latency_by_stage() -> None:
    rows = [
        {"total_ms": t, "timings_ms": {"features": t / 10, "verify": t / 2}}
        for t in (100.0, 200.0, 300.0)
    ]
    found = latency(rows)
    assert found["total"] == {"median": 200.0, "p90": 280.0}
    assert found["features"]["median"] == 20.0
    assert found["verify"]["p90"] == 140.0
