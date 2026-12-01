# Large reference dataset

Extends the S2-02 reference dataset from a hand-picked list of 154 albums
to 5,000, chosen automatically from Discogs.

## How albums are chosen

`backend/scripts/build_album_list.py` searches Discogs for vinyl album
releases genre by genre, most collected first (`community.have`, the number
of Discogs users who own the release).

- One row per album: pressings of the same album share a Discogs master and
  are merged; the most collected pressing is kept.
- Skipped: compilations, singles, EPs, promos, test pressings, unofficial
  releases, "Various" artists, and releases without a cover.
- Genres take turns (rock, pop, electronic, hip hop, jazz, funk and soul,
  reggae, latin, blues, folk, classical, soundtracks), so no genre fills the
  whole list.
- `--min-have` (default 200) drops releases few people own.
- `--include datasets/reference_albums.csv` keeps the 154 hand-picked albums
  first, with their pinned release IDs, and never adds them twice.

The Discogs API documentation does not list popularity sorting for search.
A trial run showed that `sort=have` does work, with a few neighbouring
results swapped (Discogs' sort index lags behind the counts it shows). The
script treats a page as sorted when at least 90% of neighbouring pairs are
in order, and warns otherwise.

## Build it

From `backend/`, with the virtual environment active and `DISCOGS_TOKEN` set:

```bash
python -m scripts.build_album_list --target 5000 \
    --include datasets/reference_albums.csv \
    --output datasets/reference_albums_5k.csv
python -m scripts.fetch_dev_covers --albums datasets/reference_albums_5k.csv \
    --output data/reference_5k --save-ids
python -m scripts.build_index --dataset data/reference_5k --output data/index_5k
```

Rows from `build_album_list` carry the cover URL, so `fetch_dev_covers`
downloads each cover with one request instead of three. Covers already on
disk are not downloaded again, a failing album is reported and skipped,
requests are retried on rate limits and server errors, and `covers.csv` is
written even after Ctrl+C. To resume or retry failures, run the same command
again.

The backend uses the large index automatically when
`backend/data/index_5k/embeddings.npy` exists, and falls back to the small
development index (`data/index`) otherwise. Set `JAMSCAN_INDEX_DIR` only to
use a different folder. On startup the server logs
`Recognition ready with N reference covers.`, which shows the index in use.

## Cleaner covers from masters

The covers above are each pressing's main image. On Discogs these are often
user photos of one copy (a record on a table, shrink-wrap, other objects),
which match camera crops less well. The *master* release, which groups all
pressings of an album, usually has a clean front cover as its `primary`
image. To replace the covers, without touching `data/reference_5k`:

```bash
# 1. Download master covers into a new folder (about 1.5 hours for 5,000
#    albums at the Discogs limit; resumable).
python -m scripts.fetch_master_covers --albums datasets/reference_albums_5k.csv \
    --reference data/reference_5k --output data/reference_5k_master

# 2. Write a review page, open data/reference_5k_master/review.html, choose
#    a cover per album and click "Export choices".
python -m scripts.review_covers page

# 3. Apply the exported choices, then rebuild the index.
python -m scripts.review_covers apply --choices <Downloads>/cover_choices.csv
python -m scripts.build_index --dataset data/reference_5k_master --output data/index_5k
```

The review page puts albums without a master cover first, then the pairs
that differ most, so the review can stop once the pairs look identical. Each
album can use the master cover (the default), keep the current cover, or be
excluded from the index. Choices are saved in the browser until exported.

The backend's `GET /releases/{id}` also returns the master's primary image
as `cover_url`, falling back to the release's primary image, so the app shows
the same clean cover.

## Results

First full build on 2026-11-14 (Windows laptop, CPU):

| Item | Value |
| --- | --- |
| Albums in the list | 5,000 (154 hand-picked + 4,846 automatic) |
| Covers saved / failed | 5,000 / 0 |
| Images on disk | 506 MB |
| Index size (`embeddings.npy` + `manifest.json`) | 8.2 MB |
| Index rows, dimension | 5,000 × 384 |

Albums per genre: 404 each for Rock, Pop, Electronic, Hip Hop, Jazz,
Funk / Soul, Reggae, Latin, Blues and Folk, World, & Country; 403 each for
Classical and Stage & Screen; plus the 154 hand-picked albums. Every genre
reached its share above the default `--min-have 200`.

Albums per genre: Rock …, Pop …, Electronic …, Hip Hop …, Jazz …,
Funk / Soul …, Reggae …, Latin …, Blues …, Folk, World, & Country …,
Classical …, Stage & Screen …

## Size

- The phone is not affected: the dataset and model live on the backend,
  the app only sends the photo.
- The backend loads only the index (a few MB); recognition compares a photo
  with all 5,000 covers in a few milliseconds.
- Cover images are needed only to rebuild the index.

## Sharing

Cover images stay out of Git (`backend/data/` is ignored). The album list
`datasets/reference_albums_5k.csv` is committed, so anyone can rebuild the
same dataset. The app's index (`data/feature_index_5k`, with the SigLIP
model) is shared through the GitHub Release
[data-5k-v1](https://github.com/emrecandir9/JamScan/releases/tag/data-5k-v1);
see [RECOGNITION.md](RECOGNITION.md) for how recognition works and how to
set up a machine. The DINOv2 index (`data/index_5k`) is only used by
`POST /recognitions` for the S2-03 evaluation.

## Live-scanning index (S3-03)

`POST /scans` (whole-frame recognition) uses a second index made from the
same covers: RootSIFT keypoints per cover plus SigLIP embeddings. Build it
from the folder that holds the reviewed covers, so both indexes use the
same images:

```bash
python -m scripts.build_feature_index --dataset data/reference_5k_master \
    --output data/feature_index_5k
```

The backend uses `backend/data/feature_index_5k` automatically when
`features.npz` is there, and falls back to `data/feature_index` otherwise.
On startup it logs `Frame recognition ready with N reference covers.`

Descriptors are stored as bytes (`uint8`). Measured on the 5,012-cover
index on 2026-12-01 (MacBook, 24 GB RAM), before and after that change:

| Item | float16 on disk, float32 in RAM | `uint8` |
| --- | --- | --- |
| `features.npz` | 1.85 GB | 0.95 GB |
| Peak RAM while loading | 8.4 GB | 2.4 GB |
| Load time | 9.6 s | 4.4 s |
| Peak RAM while building (with SigLIP) | not measured | 3.7 GB (7.4 min) |
| Shop clips (S3-03 round 3) | 22/23 albums, 0 wrong, 206 ms/frame | 22/23 albums, 0 wrong, 161 ms/frame |

Download the index from the GitHub Release
[data-5k-v1](https://github.com/emrecandir9/JamScan/releases/tag/data-5k-v1)
(see [RECOGNITION.md](RECOGNITION.md#set-up-a-machine)); building it is only
for publishing a new version. A new version is zipped from `backend/` with
`tar -a -c -f feature_index_5k.zip data/feature_index_5k models/siglip-base-patch16-224.onnx`
and published as a new release (`data-5k-v2`, …), never by replacing the
files of an existing one. An index built before the `uint8` change is
refused with "Feature index built with other settings. Rebuild it."

## Next

- Measure accuracy again with the S2-03 evaluation: more albums means more
  look-alike covers, so a small drop is expected and worth reporting.
- Run `scripts/validate_dataset.py` on this dataset once S2-02 (PR #16) is
  merged into main.