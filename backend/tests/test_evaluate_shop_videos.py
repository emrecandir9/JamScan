from scripts.evaluate_shop_videos import Frame, score_visits


def visit(release_id: str, start: int, end: int, clip: str = "a") -> dict[str, str]:
    return {
        "clip": clip,
        "start_ms": str(start),
        "end_ms": str(end),
        "release_id": release_id,
    }


def test_a_visit_is_found_only_while_its_cover_is_in_view():
    visits = [visit("1", 0, 400), visit("1", 1000, 1400), visit("2", 0, 400)]
    frames = [Frame("a", 200, ("1",)), Frame("a", 400, ("1",))]

    result = score_visits(frames, visits)

    assert [v["frames_found"] for v in result["per_visit"]] == [2, 0, 0]
    assert (result["found"], result["visits"], result["wrong"]) == (1, 3, [])


def test_an_album_that_is_not_in_view_is_wrong():
    frames = [
        Frame("a", 200, ("9",)),  # never in the videos
        Frame("a", 800, ("1",)),  # after the visit
        Frame("b", 200, ("1",)),  # other clip
    ]

    result = score_visits(frames, [visit("1", 0, 400)])

    assert result["found"] == 0
    assert [(w["clip"], w["ms"], w["release_id"]) for w in result["wrong"]] == [
        ("a", 200, "9"),
        ("a", 800, "1"),
        ("b", 200, "1"),
    ]
