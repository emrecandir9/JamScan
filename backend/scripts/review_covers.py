"""Review master covers by eye before they are embedded.

Two steps, run from ``backend/``::

    # 1. Write a review page comparing the current and the master covers.
    python -m scripts.review_covers page
    #    Open data/reference_5k_master/review.html in a browser, choose a
    #    cover for each album, and click "Export choices" (cover_choices.csv).

    # 2. Apply the exported choices to the master dataset's covers.csv.
    python -m scripts.review_covers apply --choices ~/Downloads/cover_choices.csv

    # 3. Build the index from the reviewed dataset.
    python -m scripts.build_index --dataset data/reference_5k_master \\
        --output data/index_5k

Choices are ``new`` (master cover), ``old`` (keep the current cover),
``both`` (index both covers) or ``exclude`` (leave the album out). A pressing
can have a different cover from the original album (a reissue, a remix, a
regional edition), and both pictures are then correct; with ``both`` the
index keeps one reference per picture and the app recognises either. On the
page, pairs that differ default to ``both`` and near-identical pairs to
``new``. Albums whose master cover could not be downloaded keep the current
cover. The page sorts the albums whose two covers differ the most first.
"""

import argparse
import csv
import html
import json
import os
import shutil
import sys
from pathlib import Path

import numpy as np
from PIL import Image, UnidentifiedImageError

CHOICES = ("new", "old", "both", "exclude")
COVER_COLUMNS = ("release_id", "artist", "title", "year", "image")
PAGE_NAME = "review.html"


def read_csv(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as file:
        return [
            {key: (value or "").strip() for key, value in row.items()}
            for row in csv.DictReader(file)
        ]


def first_rows(rows: list[dict[str, str]]) -> dict[str, dict[str, str]]:
    """The first row of each release (a release may have several photos)."""
    result: dict[str, dict[str, str]] = {}
    for row in rows:
        result.setdefault(row["release_id"], row)
    return result


def difference_hash(path: Path) -> int | None:
    """64-bit dHash: neighbouring brightness comparisons on a 9x8 thumbnail."""
    try:
        with Image.open(path) as image:
            grey = image.convert("L").resize((9, 8), Image.Resampling.LANCZOS)
    except (OSError, UnidentifiedImageError):
        return None
    pixels = np.asarray(grey, dtype=np.int16)
    bits = 0
    for brighter in (pixels[:, :-1] > pixels[:, 1:]).flatten():
        bits = (bits << 1) | int(brighter)
    return bits


def difference(old: Path, new: Path) -> int | None:
    """Differing hash bits (0 = same picture, about 32 = unrelated)."""
    a, b = difference_hash(old), difference_hash(new)
    return None if a is None or b is None else (a ^ b).bit_count()


def review_items(old_dir: Path, new_dir: Path) -> list[dict]:
    """One item per album of the current dataset, most different first."""
    old = first_rows(read_csv(old_dir / "covers.csv"))
    new = first_rows(read_csv(new_dir / "covers.csv"))
    sources = (
        first_rows(read_csv(new_dir / "sources.csv"))
        if (new_dir / "sources.csv").is_file()
        else {}
    )
    items = []
    for number, (release_id, row) in enumerate(old.items(), start=1):
        if number % 500 == 0:
            print(f"compared {number}/{len(old)}", file=sys.stderr)
        old_image = old_dir / row["image"]
        new_row = new.get(release_id)
        new_image = new_dir / new_row["image"] if new_row else None
        items.append(
            {
                "id": release_id,
                "artist": row["artist"],
                "title": row["title"],
                "year": row.get("year", ""),
                "old": Path(os.path.relpath(old_image, new_dir)).as_posix(),
                "new": new_row["image"] if new_row else None,
                "source": (sources.get(release_id) or {}).get("source", ""),
                "diff": (
                    difference(old_image, new_image) if new_image is not None else None
                ),
            }
        )
    # Missing master covers first, then the biggest differences.
    items.sort(key=lambda item: (item["diff"] is not None, -(item["diff"] or 0)))
    return items


def write_page(new_dir: Path, items: list[dict]) -> Path:
    data = json.dumps(items, ensure_ascii=False).replace("</", "<\\/")
    storage_key = f"jamscan-cover-review:{new_dir.resolve().as_posix()}"
    page = (
        PAGE_TEMPLATE.replace("__DATA__", data)
        .replace("__KEY__", json.dumps(storage_key))
        .replace("__TITLE__", html.escape(new_dir.name))
    )
    path = new_dir / PAGE_NAME
    path.write_text(page, encoding="utf-8")
    return path


def read_choices(path: Path) -> dict[str, str]:
    choices = {}
    for row in read_csv(path):
        choice = row.get("choice", "")
        if choice not in CHOICES:
            raise ValueError(f"unknown choice {choice!r} for {row.get('release_id')}")
        choices[row["release_id"]] = choice
    return choices


def apply_choices(
    old_dir: Path, new_dir: Path, choices: dict[str, str]
) -> dict[str, int]:
    """Rewrite ``new_dir/covers.csv`` from the choices; return counts."""
    old = first_rows(read_csv(old_dir / "covers.csv"))
    new = first_rows(read_csv(new_dir / "covers.csv"))
    rows = []
    counts = dict.fromkeys(CHOICES, 0)
    for release_id, old_row in old.items():
        choice = choices.get(release_id, "new")
        if choice in ("new", "both") and release_id not in new:
            choice = "old"  # The master cover was never downloaded.
        counts[choice] += 1
        if choice == "exclude":
            continue
        if choice in ("new", "both"):
            rows.append(new[release_id])
        if choice in ("old", "both"):
            # Copy the current cover in, so the dataset folder stands alone.
            source = old_dir / old_row["image"]
            image = f"images/{release_id}_current{source.suffix or '.jpg'}"
            (new_dir / image).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, new_dir / image)
            rows.append({**old_row, "image": image})
    with (new_dir / "covers.csv").open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(
            file, fieldnames=COVER_COLUMNS, lineterminator="\n", extrasaction="ignore"
        )
        writer.writeheader()
        writer.writerows(rows)
    return counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("step", choices=("page", "apply"))
    parser.add_argument("--current", type=Path, default=Path("data/reference_5k"))
    parser.add_argument("--master", type=Path, default=Path("data/reference_5k_master"))
    parser.add_argument("--choices", type=Path, help="CSV exported from the page")
    args = parser.parse_args()

    if args.step == "page":
        path = write_page(args.master, review_items(args.current, args.master))
        print(f"Open {path.resolve()} in a browser.")
        return 0

    if args.choices is None:
        parser.error("apply needs --choices <exported cover_choices.csv>")
    counts = apply_choices(args.current, args.master, read_choices(args.choices))
    print(
        f"{args.master / 'covers.csv'}: {counts['new']} master only, "
        f"{counts['old']} current only, {counts['both']} both, "
        f"{counts['exclude']} excluded."
    )
    print(
        "Next: python -m scripts.build_index "
        f"--dataset {args.master.as_posix()} --output data/index_5k"
    )
    return 0


PAGE_TEMPLATE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Cover review: __TITLE__</title>
<style>
  :root { color-scheme: light dark; --bg: #f6f6f4; --card: #fff; --ink: #1d1d1b;
    --muted: #6b6b66; --line: #ddd; --new: #2f6fd6; --old: #8a6d00;
    --exclude: #b3261e; }
  @media (prefers-color-scheme: dark) { :root { --bg: #171716; --card: #222220;
    --ink: #ececea; --muted: #a0a09a; --line: #3a3a37; --new: #7aa7f0;
    --old: #e0c25a; --exclude: #f2867e; } }
  * { box-sizing: border-box; }
  body { margin: 0; font: 14px/1.4 system-ui, sans-serif; background: var(--bg);
    color: var(--ink); }
  header { position: sticky; top: 0; z-index: 1; display: flex; flex-wrap: wrap;
    gap: 12px; align-items: center; padding: 10px 16px; background: var(--card);
    border-bottom: 1px solid var(--line); }
  header h1 { font-size: 16px; margin: 0 8px 0 0; }
  header .help { color: var(--muted); flex-basis: 100%; font-size: 12px; }
  button, select { font: inherit; padding: 5px 10px; border-radius: 6px;
    border: 1px solid var(--line); background: var(--card); color: var(--ink);
    cursor: pointer; }
  #grid { display: grid; gap: 12px; padding: 16px;
    grid-template-columns: repeat(auto-fill, minmax(330px, 1fr)); }
  .card { background: var(--card); border: 2px solid var(--line);
    border-radius: 10px; padding: 10px; outline: none; }
  .card:focus { box-shadow: 0 0 0 3px color-mix(in srgb, var(--new) 40%, transparent); }
  .card[data-choice=new] { border-color: var(--new); }
  .card[data-choice=old] { border-color: var(--old); }
  .card[data-choice=both] { border-color: var(--ink); }
  .card[data-choice=exclude] { border-color: var(--exclude); opacity: .55; }
  .card[data-decided=false] { border-style: dashed; }
  .meta { display: flex; justify-content: space-between; gap: 8px; }
  .name { font-weight: 600; overflow: hidden; text-overflow: ellipsis;
    white-space: nowrap; }
  .tag { color: var(--muted); font-size: 12px; white-space: nowrap; }
  .pair { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; margin: 8px 0; }
  figure { margin: 0; cursor: pointer; }
  figure img { width: 100%; aspect-ratio: 1; object-fit: contain;
    background: color-mix(in srgb, var(--ink) 6%, transparent); border-radius: 6px;
    border: 3px solid transparent; display: block; }
  figcaption { color: var(--muted); font-size: 12px; text-align: center; }
  .card[data-choice=old] .old img { border-color: var(--old); }
  .card[data-choice=new] .new img { border-color: var(--new); }
  .card[data-choice=both] .old img { border-color: var(--old); }
  .card[data-choice=both] .new img { border-color: var(--new); }
  .missing { display: grid; place-items: center; aspect-ratio: 1;
    color: var(--muted); border: 1px dashed var(--line); border-radius: 6px; }
  .actions { display: flex; gap: 6px; }
  .actions button { flex: 1; font-size: 12px; }
  .actions button[aria-pressed=true] { background: var(--ink); color: var(--card); }
  #more { display: block; margin: 0 auto 24px; }
</style>
</head>
<body>
<header>
  <h1>Cover review</h1>
  <label>Show
    <select id="filter">
      <option value="different">Different covers (diff &gt; 4)</option>
      <option value="undecided">Not reviewed yet</option>
      <option value="old">Kept current</option>
      <option value="both">Kept both</option>
      <option value="exclude">Excluded</option>
      <option value="all">All albums</option>
    </select>
  </label>
  <span id="count"></span>
  <button id="export">Export choices</button>
  <span class="help">Two different covers can both be right (a reissue or
    remix with new art): keep both, and the app recognises either. Pick one only
    when the other is a messy photo or a wrong album; exclude when neither is
    usable. Keyboard on a focused card: 1 = master, 2 = current, 3 = both,
    4 = exclude, Space = accept as shown; the next card gets focus. Untouched
    pairs that differ keep both; near-identical pairs use the master. Choices
    are saved in this browser until you export them.</span>
</header>
<main id="grid"></main>
<button id="more" hidden>Show more</button>
<script>
const ITEMS = __DATA__;
const KEY = __KEY__;
const PAGE = 120;
const saved = JSON.parse(localStorage.getItem(KEY) || "{}");
const grid = document.getElementById("grid");
const filter = document.getElementById("filter");
const more = document.getElementById("more");
let shown = PAGE;

const DIFFERENT = 4;
const defaultChoice = (item) =>
  !item.new ? "old" : item.diff > DIFFERENT ? "both" : "new";
const choiceOf = (item) => saved[item.id] || defaultChoice(item);

function visible(item) {
  switch (filter.value) {
    case "different": return item.diff === null || item.diff > DIFFERENT;
    case "undecided": return !(item.id in saved);
    case "all": return true;
    default: return choiceOf(item) === filter.value;
  }
}

function figure(cls, src, caption) {
  const fig = document.createElement("figure");
  fig.className = cls;
  if (src) {
    const img = document.createElement("img");
    img.loading = "lazy";
    img.src = src;
    img.alt = caption;
    fig.append(img);
  } else {
    const box = document.createElement("div");
    box.className = "missing";
    box.textContent = "not downloaded";
    fig.append(box);
  }
  const cap = document.createElement("figcaption");
  cap.textContent = caption;
  fig.append(cap);
  return fig;
}

function card(item) {
  const el = document.createElement("article");
  el.className = "card";
  el.tabIndex = 0;
  el.dataset.id = item.id;
  const meta = document.createElement("div");
  meta.className = "meta";
  const name = document.createElement("span");
  name.className = "name";
  const year = item.year ? ` (${item.year})` : "";
  name.textContent = `${item.artist} – ${item.title}${year}`;
  name.title = name.textContent;
  const tag = document.createElement("span");
  tag.className = "tag";
  tag.textContent = item.diff === null ? "no master" : `diff ${item.diff}` +
    (item.source === "release" ? " · release img" : "");
  meta.append(name, tag);
  const pair = document.createElement("div");
  pair.className = "pair";
  const oldFig = figure("old", item.old, "Current");
  const newLabel = item.source === "release" ? "Release primary" : "Master";
  const newFig = figure("new", item.new, newLabel);
  oldFig.onclick = () => choose(el, item, "old");
  if (item.new) newFig.onclick = () => choose(el, item, "new");
  pair.append(oldFig, newFig);
  const actions = document.createElement("div");
  actions.className = "actions";
  const buttons = [
    ["new", "Master"], ["old", "Current"], ["both", "Both"], ["exclude", "Exclude"],
  ];
  for (const [value, label] of buttons) {
    const b = document.createElement("button");
    b.textContent = label;
    b.dataset.value = value;
    b.disabled = (value === "new" || value === "both") && !item.new;
    b.onclick = () => choose(el, item, value);
    actions.append(b);
  }
  el.append(meta, pair, actions);
  el.onkeydown = (event) => {
    const keys = {
      "1": "new", "2": "old", "3": "both", "4": "exclude", " ": choiceOf(item),
    };
    const value = keys[event.key];
    if (!value || ((value === "new" || value === "both") && !item.new)) return;
    event.preventDefault();
    choose(el, item, value);
    el.nextElementSibling?.focus();
  };
  paint(el, item);
  return el;
}

function paint(el, item) {
  const choice = choiceOf(item);
  el.dataset.choice = choice;
  el.dataset.decided = String(item.id in saved);
  for (const b of el.querySelectorAll(".actions button")) {
    b.setAttribute("aria-pressed", String(b.dataset.value === choice));
  }
}

function choose(el, item, value) {
  saved[item.id] = value;
  localStorage.setItem(KEY, JSON.stringify(saved));
  paint(el, item);
  counts();
}

function counts() {
  const total = ITEMS.length;
  const reviewed = ITEMS.filter((i) => i.id in saved).length;
  const n = (choice) => ITEMS.filter((i) => choiceOf(i) === choice).length;
  document.getElementById("count").textContent =
    `${reviewed}/${total} reviewed · ${n("both")} both · ${n("old")} current` +
    ` · ${n("exclude")} excluded`;
}

function render() {
  const list = ITEMS.filter(visible);
  grid.replaceChildren(...list.slice(0, shown).map(card));
  more.hidden = list.length <= shown;
  more.textContent = `Show more (${list.length - shown} left)`;
  counts();
}

filter.onchange = () => { shown = PAGE; render(); };
more.onclick = () => { shown += PAGE; render(); };
document.getElementById("export").onclick = () => {
  const lines = ["release_id,choice", ...ITEMS.map((i) => `${i.id},${choiceOf(i)}`)];
  const link = document.createElement("a");
  const csv = new Blob([lines.join("\\n") + "\\n"], { type: "text/csv" });
  link.href = URL.createObjectURL(csv);
  link.download = "cover_choices.csv";
  link.click();
};
render();
</script>
</body>
</html>
"""


if __name__ == "__main__":
    raise SystemExit(main())
