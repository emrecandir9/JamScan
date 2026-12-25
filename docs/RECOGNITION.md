# How recognition works

This is the reference for the current recognition setup: what the app sends,
how the server finds covers, which files it needs, and how to set up a
machine. The history and experiments are in [S3-03](S3-03.md); the dataset
is described in [LARGE_DATASET.md](LARGE_DATASET.md).

## App → server

1. Every scan mode (live camera, photo scan, video import) sends a whole
   JPEG frame to `POST /scans`.
2. The server returns each cover it recognised in the frame:
   - `release_id`, `artist`, `title` (and `year`);
   - `quad`: the cover's outline as 4 corners;
   - `method`: `geometry` or `appearance` (see below);
   - `score`: matching points for `geometry`, similarity for `appearance`.
3. For each recognised cover, the app calls `GET /releases/{release_id}` for
   the Discogs details (tracklist, label, cover image) and iTunes previews.

## How `/scans` finds covers

1. **Keypoints.** The frame is scaled to 960 px and the server finds
   RootSIFT keypoints in it: small distinctive spots such as letter corners
   and edges.
2. **Voting.** Each keypoint votes for the nearest reference cover in a FAISS
   index that holds 500 keypoints per cover.
3. **Shape check.** The 10 covers with the most votes are checked with a
   homography (the matching points must line up like a flat cover seen at an
   angle). A cover is accepted with at least 15 matching points covering at
   least 25% of it, or with at least 80 points.
4. **Appearance fallback.** If nothing matches by shape, the server compares
   SigLIP embeddings of the candidate area with the reference covers. A
   match needs a similarity of at least 0.78 and a lead of at least 0.05 over
   the next album. This catches dark, low-texture covers that have too few
   keypoints.

## Files the server uses

Paths are relative to `backend/`:

| File | Purpose |
| --- | --- |
| `data/feature_index_5k/features.npz` | Keypoints of every reference cover |
| `data/feature_index_5k/siglip.npy` | SigLIP embeddings of every reference cover |
| `data/feature_index_5k/manifest.json` | Album of each cover; feature version `rootsift-1024up-1500-u8-v2` |
| `models/siglip-base-patch16-224.onnx` | SigLIP model for the appearance fallback |

If `data/feature_index_5k` is missing, the server falls back to the small
development index `data/feature_index` (154 covers, built from
`data/reference`). To use other locations, set `JAMSCAN_FEATURE_INDEX_DIR`
and `JAMSCAN_SIGLIP_PATH`.

## Where the index comes from

1. `datasets/reference_albums_5k.csv`: the 5,000 albums (154 hand-picked,
   then the most collected vinyl albums from 12 genres).
2. Master-cover review (`scripts.fetch_master_covers`, `scripts.review_covers`):
   clean master covers replace pressing photos, and albums whose editions
   have different art keep both covers. The result is
   `data/reference_5k_master`: 5,279 covers for 5,000 albums.
3. `scripts/build_feature_index.py` builds `data/feature_index_5k` from it.
4. The index and the SigLIP model are published as the GitHub Release
   [data-5k-v1](https://github.com/emrecandir9/JamScan/releases/tag/data-5k-v1).
5. More albums are appended to a copy of the index with
   `scripts/add_to_feature_index.py`, from an album list or from covers
   verified after failed scans (`POST /catalogue/additions`). See
   [S3-06](S3-06.md).

## Set up a machine

**Everyone uses the release. Nobody needs to build the index.**

1. Download `feature_index_5k.zip` from the
   [latest release](https://github.com/emrecandir9/JamScan/releases/latest)
   into `backend/`.
2. In `backend/`, run:

   ```bash
   tar -xf feature_index_5k.zip
   ```

   This creates `data/feature_index_5k/` and
   `models/siglip-base-patch16-224.onnx`.
3. Start the server from `backend/`. The log must say
   `Frame recognition ready with 5279 reference covers.`
   - `Frame recognition disabled`: the index folder is missing or was built
     with another feature version.
   - `Low-texture fallback off`: the SigLIP model or `siglip.npy` is missing.

The server needs about 2.4 GB of free RAM for the 5k index.

**Building** is only for whoever publishes a new version (see
[LARGE_DATASET.md](LARGE_DATASET.md#live-scanning-index-s3-03)). If the covers
change, build again and publish `data-5k-v2`; never replace the files of an
existing release.

## Not used by the app

`POST /recognitions` with DINOv2 (`models/dinov2-small.onnx`,
`data/index_5k`) identifies a single cropped cover. The app no longer calls
it; it stays for the S2-03 evaluation only.

## Measured results

On Emre's record-shop clips, with the release index plus eight covers it does
not have: 22 of 23 cover visits found, 0 wrong. The release index alone finds
14 of the 15 visits whose cover it has, and names one album that is not in view in 2
of 436 frames. See [S4-05.md](S4-05.md) for these runs and for the accuracy
on unknown records and hard covers.
