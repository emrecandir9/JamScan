# S3-04: evaluate recognition on the 5,000-album index (design)

Owner: Emre. Reviewer: Olena. 3 SP. Sprint 3 ends 2026-12-16.

## Why

Backlog (sprint2.pdf §2.5): run systematic recognition experiments with the
5,000-album index and an independent set of real album photographs; measure
top-1/top-5 accuracy, latency, false matches and unknown-cover rejection;
compare with earlier evaluations; document threshold adjustments.

Earlier numbers are either synthetic (S2-03: augmented reference covers, old
DINOv2 method) or come from the five shop videos that S3-03 was tuned on.
Neither is independent.

## Decisions

- **Photo source: Discogs only** (Emre, 2026-12-13). No own photos.
- **Method under test:** the whole-frame recognizer the app uses
  (`FrameRecognizer`, `POST /scans`), on the `data-5k-v1` index.

## Approaches considered

1. Discogs user photos of physical copies (chosen): independent of tuning,
   hundreds of images in minutes. Some are flat scans, back covers or labels,
   so they need screening.
2. Own phone photos: most realistic, but Emre can't take them before the
   deadline.
3. Shop video frames: already used for tuning; kept only as a comparison row.

## Design

**Photo set.** A seeded random sample of about 300 albums from the index and
about 150 albums not in it (Discogs masters found through database search,
excluding every master, and every artist + title, that is in the index).
For each album, the primary image of a pressing is used, preferring a
pressing other than the master's main release, so the image differs from the
reference the index was built from. Any image whose Discogs file name equals
the reference image's, or that is a near-duplicate of it, is dropped.

**Screening.** Before any recognition is run, each image is labelled by eye
from contact sheets: `photo` (a photo of the physical front cover), `scan`
(a flat scan of the front) or `reject` (back, label, vinyl only, unreadable).
Results are reported for photos and scans separately; rejects are left out.
Labelling happens before scoring, so it can't be biased by the results.

**Scoring** (new script `scripts/evaluate_frames.py`):

- Each image is downscaled the way the app sends it, then run through
  `FrameRecognizer.recognize`.
- Top-1: the true album is among the accepted covers. Top-5: it is among the
  first five retrieval candidates.
- Wrong match: an accepted cover that isn't the true album (listed for a
  manual check, since a photo can show other records).
- Unknown covers: rejected when nothing is accepted.
- Latency: the recognizer's timings per stage plus the total (median, p90).
- Threshold sweep: re-run with a few `FrameSettings` values (`min_inliers`,
  the appearance score and margin) and report accuracy against false matches.

**Kept in git:** the image list (release IDs, image URLs, labels) as a CSV,
the JSON report in `docs/evidence/`, the script and its tests, and
`docs/S3-04.md`. **Not in git:** the images (under the ignored
`backend/data/`).

**Comparison table:** S2-03 (DINOv2, synthetic), S3-03 shop videos and the
new set. The old DINOv2 method is not rerun: its only local index has 42
albums, not 5,000.

## Non-goals

- No change to recognition code unless the sweep shows a clear improvement.
  Any threshold change is proposed in the write-up and made in its own PR.
- No phone run. The evaluation runs on the backend only.
