import csv
from pathlib import Path

from PIL import Image

from scripts.review_covers import (
    apply_choices,
    difference,
    review_items,
    write_page,
)


def save(path: Path, colour: tuple[int, int, int], stripe: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    image = Image.new("RGB", (64, 64), colour)
    if stripe:
        for x in range(0, 64, 8):
            for y in range(64):
                image.putpixel((x, y), (255, 255, 255))
    image.save(path)


def write_covers(folder: Path, rows: list[dict[str, str]]) -> None:
    with (folder / "covers.csv").open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(
            file, fieldnames=["release_id", "artist", "title", "year", "image"]
        )
        writer.writeheader()
        writer.writerows(rows)


def make_datasets(tmp_path: Path) -> tuple[Path, Path]:
    old, new = tmp_path / "current", tmp_path / "master"
    rows = []
    for release_id in ("1", "2", "3"):
        save(old / "images" / f"{release_id}.png", (40, 80, 120), stripe=True)
        rows.append(
            {
                "release_id": release_id,
                "artist": "Artist",
                "title": f"Album {release_id}",
                "year": "2000",
                "image": f"images/{release_id}.png",
            }
        )
    write_covers(old, rows)
    # Album 1 is unchanged, album 2 differs, album 3 has no master cover.
    save(new / "images" / "1.png", (40, 80, 120), stripe=True)
    save(new / "images" / "2.png", (200, 30, 30))
    write_covers(new, rows[:2])
    return old, new


def read_rows(folder: Path) -> dict[str, dict[str, str]]:
    with (folder / "covers.csv").open(newline="", encoding="utf-8") as file:
        return {row["release_id"]: row for row in csv.DictReader(file)}


def test_identical_covers_have_no_difference(tmp_path) -> None:
    save(tmp_path / "a.png", (10, 20, 30), stripe=True)
    save(tmp_path / "b.png", (10, 20, 30), stripe=True)

    assert difference(tmp_path / "a.png", tmp_path / "b.png") == 0


def test_items_put_missing_and_different_covers_first(tmp_path) -> None:
    old, new = make_datasets(tmp_path)

    items = review_items(old, new)

    assert [item["id"] for item in items] == ["3", "2", "1"]
    assert items[0]["new"] is None
    assert items[2]["diff"] == 0
    assert items[0]["old"] == "../current/images/3.png"


def test_page_is_written_with_the_items(tmp_path) -> None:
    old, new = make_datasets(tmp_path)

    page = write_page(new, review_items(old, new)).read_text(encoding="utf-8")

    assert "Album 2" in page
    assert "__DATA__" not in page


def test_apply_uses_the_choices(tmp_path) -> None:
    old, new = make_datasets(tmp_path)

    counts = apply_choices(old, new, {"1": "exclude", "2": "old"})

    rows = read_rows(new)
    assert counts == {"new": 0, "old": 2, "both": 0, "exclude": 1}
    assert "1" not in rows
    assert rows["2"]["image"] == "images/2_current.png"
    assert (new / "images" / "2_current.png").is_file()
    # Album 3 had no master cover, so it keeps the current one.
    assert rows["3"]["image"] == "images/3_current.png"


def test_both_keeps_two_references_for_one_release(tmp_path) -> None:
    old, new = make_datasets(tmp_path)

    counts = apply_choices(old, new, {"2": "both", "3": "both"})

    with (new / "covers.csv").open(newline="", encoding="utf-8") as file:
        images = [row["image"] for row in csv.DictReader(file)]
    assert counts["both"] == 1
    assert "images/2.png" in images
    assert "images/2_current.png" in images
    # Album 3 has no master cover, so "both" falls back to the current one.
    assert counts["old"] == 1


def test_untouched_albums_use_the_master_cover(tmp_path) -> None:
    old, new = make_datasets(tmp_path)

    apply_choices(old, new, {})

    assert read_rows(new)["2"]["image"] == "images/2.png"
