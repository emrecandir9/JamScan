# JamSCAN backend

FastAPI backend for JamSCAN. `GET /health` returns `{"status":"ok"}` without
external services. `POST /recognitions` identifies an album cover (S2-03).

See [setup](../docs/SETUP.md) for Python, Docker, and check commands, and
[contribution guidelines](../CONTRIBUTING.md) for team conventions.

## Preview ranking (S4-01)

Set `LASTFM_API_KEY` in the backend process to enable listener counts for
iTunes previews. Without counts, previews stay in release order. See
[setup and verification](../docs/S4-01.md).

## Album-cover recognition (S2-03)

Recognition needs a model and a reference index, which are not stored in Git:

```bash
python -m scripts.download_model
python -m scripts.fetch_dev_covers   # needs DISCOGS_TOKEN
python -m scripts.build_index
```

Without them the API still starts and `/recognitions` returns `503`. See
[S2-03](../docs/S2-03.md) for the API contract, the dataset format, settings,
and validation results.

## Whole-frame recognition (S3-03)

`POST /scans` finds every known cover in a whole camera frame and returns
each one's outline. The app uses it for every scan mode.

**Set up:** download `feature_index_5k.zip` from the
[latest release](https://github.com/emrecandir9/JamScan/releases/latest)
into `backend/` and unzip it there:

```bash
tar -xf feature_index_5k.zip
```

The server log should then say
`Frame recognition ready with 5279 reference covers.` Without an index,
`/scans` returns `503`. See [RECOGNITION.md](../docs/RECOGNITION.md) for how
recognition works and [S3-03](../docs/S3-03.md), round 3, for the method and
results.

**Only to build a new version** of the index (the SigLIP export needs
PyTorch, which is not a backend dependency):

```bash
python -m pip install torch transformers   # once, only for the export
python -m scripts.export_siglip
python -m scripts.build_feature_index --dataset data/reference_5k_master \
    --output data/feature_index_5k
```

## Adding albums (S3-06)

More covers are appended to a copy of an index, without a rebuild:

```bash
python -m scripts.add_to_feature_index --albums datasets/reference_albums_extra.csv --limit 100
JAMSCAN_FEATURE_INDEX_DIR=data/feature_index_5k_plus uvicorn app.main:app
```

`POST /catalogue/additions` (form fields `release_id` and `image`) is called by
the app after a failed scan and a manual search pick. It queues the album's
Discogs cover in `data/catalogue_additions/`, but only if that cover is found
in the photo. Additions are off unless the server has a key
(`JAMSCAN_ADDITIONS_KEY`), which the app sends while a profile is signed in, and
are rate-limited. Every day at `JAMSCAN_CATALOGUE_UPDATE_AT` (default `04:00`,
`off` to disable) the server adds queued covers without a restart and saves the
grown index in `data/catalogue_additions/feature_index`, which it loads at the next
start. `GET /catalogue/status` shows the state. See [S3-06](../docs/S3-06.md) and [S4-06](../docs/S4-06.md).

## External API validation (S1-05)

With the development environment activated, run from `backend/`:

```bash
python -m scripts.validate_apis --provider itunes
python -m scripts.validate_apis
```

The first command checks public iTunes song search and an HTTPS audio preview.
The second also checks Discogs; authenticated checks require `DISCOGS_TOKEN`.
Without it, public metadata is still checked and the report exits nonzero to
show incomplete validation. See [S1-05](../docs/S1-05.md) for credentials,
options, live evidence, rate limits, and preview usage conditions.

All five live checks passed with a locally configured Discogs token on
2026-10-04. The sanitized report is saved in
[S1-05 evidence](../docs/evidence/S1-05-api-validation.json). To rerun with your
local `.env`, first export its variables as described in the S1-05 guide; the
script does not load that file automatically.

These are source-checkout development tools using the existing `httpx` dev
dependency. They are not included in the production backend package/container.
Normal tests use mocked HTTP and do not contact external providers.
