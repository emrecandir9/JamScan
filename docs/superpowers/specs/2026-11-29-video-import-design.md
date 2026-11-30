# Video import: add a whole shelf to a collection

Date: 2026-11-29. Status: draft for review.

## Intent

A user films their records once and the app adds all of them to a
collection as owned. Three moments call for it:

- They just installed JamScan and want their existing shelf in the app.
- They want to bring their list up to date.
- They bought a stack of records and want to add them in one go.

The video is short (a shelf filmed at walking pace). The value is
speed: one video instead of scanning records one by one. The result
must be trustworthy, so the user reviews what was found before
anything is added, and is told plainly that some records may have been
missed.

## Goals

- Pick a video from the phone's gallery and find every known record in
  it.
- Show the records found as a checkbox list. "Select all" at the top.
  The bottom button reads **Add all** when every row is ticked and
  **Add N selected** otherwise.
- Add the ticked records to a collection the user picks, as owned
  vinyl.
- Help the user find what was missed: a strip of frames from the video
  with recognised records outlined ("what we saw"), tap-to-identify on
  that strip, blurry stretches named by timestamp, and Scan it / Search
  buttons.

## Non-goals

- Recording a video inside the app. The live scanner already covers
  filming in the moment.
- Removing records. An import only ever adds, even when it is used to
  refresh a list. Records missing from the video stay in the
  collection.
- Wishlists. Video import is for records the user owns.
- Saving imports. Once the user leaves the result screen the import is
  gone. Nothing new goes into scan history.
- Guests. Guests have no lists.
- Server changes. The feature uses the existing `POST /scans` and
  `POST /recognitions` as they are.

## Anti-goals (would make it a failure even if it works)

- Wrong records added without the user seeing them. Every row shows our
  catalogue cover so the user can check it by eye. Nothing is added
  without the review step.
- A list that looks complete when it is not. The "some records may be
  missing" message is always shown, not only when we suspect a miss.
- Duplicates in a collection. Records already in the chosen collection
  are marked and start unticked, and `addAlbum` skips them anyway.
- Guessing at unknown covers. The app does not flag "unidentified
  covers" on its own. Server-side cover-shape detection was dropped in
  S3-03 round 3 because it outlined keyboards, screens and shelf gaps
  (see `docs/S3-03.md`).

## Constraints

- Recognition goes through the existing server path. `POST /scans`
  takes one whole JPEG frame and returns every known cover in it with
  its corners and method (`geometry` or `appearance`). See
  `mobile/lib/services/frame_scan_api.dart`. The server takes about
  0.3 s per frame. Uploads are limited to 10 MB.
- The index has about 5,000 albums. Records outside it cannot be
  recognised.
- Rules from live scanning that carry over: a `geometry` answer is
  trusted on its own, an `appearance` answer needs a second agreeing
  frame (`FrameScanner`, `mobile/lib/vision/frame_scanner.dart`).
- `LibraryStore` (`mobile/lib/state/library_store.dart`) is in memory
  and only adds one album at a time. Owned means a collection entry that
  is not a ghost and has a `MediaFormat`. It is not persisted yet, so
  imported records are lost on restart like every other library change
  today. That is out of scope here.
- `POST /scans` and the frame-recognition code (commit 39c028e) are on
  the S3-03 branches but not on `main` yet. Video import has to be built
  on top of `feature/S3-03-live-recognition-tuning`, or after it merges.
- No new package for frame extraction (see Approaches).
- State is handled with ChangeNotifier/AppScope, as in the rest of the
  app.

## Approaches

1. **Phone pulls frames, server unchanged (chosen).** Native code reads
   frames with the operating system's video tools
   (`AVAssetImageGenerator` on iOS, `MediaMetadataRetriever` on
   Android) through a platform channel. The app sends sampled frames to
   the existing `POST /scans`. No server work, small uploads, the rules
   already tested on the shop clips (22/23, 0 wrong) still apply, and
   the frames for the "what we saw" strip are already on the phone.
   Cost: about 240 requests for a 2-minute video, roughly 40 to 60 s,
   with the app open on the progress screen.
2. **Upload the whole video to a new `POST /video-scans`.** OpenCV on
   the server reads the video, recognises and removes repeats. Faster
   processing, but iPhone video is 100 to 400 MB per minute, so it
   needs compressing on the phone first, a background job with progress
   polling, and frames sent back for the strip. More new code on both
   sides.
3. **Phone pulls frames with an FFmpeg package.** Same as 1, but with
   a package. Rejected: the original FFmpegKit is no longer maintained,
   the community forks add tens of MB and have GPL licensing catches,
   and the operating system already provides "frame at time t".

Emre picked approach 1.

## Design

### Entry points

- **Scan screen:** the gallery button opens a choice, *Photo* or
  *Video*. Photo keeps today's flow (`_importFromGallery` in
  `mobile/lib/screens/scan/scan_screen.dart`). Video starts the import.
- **Library empty state** ("Your library is empty" in
  `mobile/lib/screens/library/library_screen.dart`): an
  **Import a shelf video** button, since that is where a new user lands.
- A guest who chooses Video sees the existing sign-in prompt
  (`showSignInPrompt`) before the picker opens.
- The video comes from the gallery (`ImagePicker.pickVideo`, already a
  dependency).

### Limits

- Videos up to **2 minutes**. Longer videos are refused before any
  processing, with a message: "This video is longer than 2 minutes. Trim
  it or film your shelf in parts."
- A video the native side cannot open gets "Could not read this video."

### Frame sampling (phone)

- A platform channel, for example `VideoFrames`, with two calls:
  `duration(path)` and `frameAt(path, ms, maxSide)`. The second returns
  an upright JPEG at most `maxSide` pixels on its longer side (960, the
  same as live upload), rotated using the video's orientation metadata.
  Frames must be exact frames, not nearest keyframes: iOS needs zero
  time tolerance on `AVAssetImageGenerator`, Android needs
  `OPTION_CLOSEST`.
- Sample about **2 frames per second**. Within each half-second window,
  keep the sharpest frame using the same Laplacian sharpness measure
  `FrameScanner` uses. How many candidates to look at per window is
  for the builder to decide (speed versus sharpness).
- A window whose sharpest frame is still below an absolute blur
  threshold is marked **blurry** and not sent. Consecutive blurry
  windows of 1 s or more become a blurry stretch reported with
  timestamps ("0:12 to 0:15 was too blurry"). The threshold is for the
  builder to calibrate on the shop clips.

### Recognition

- Send the kept frames to `POST /scans` with **2 requests in flight**.
  A failed or timed-out frame is retried once, then counted as skipped.
- Combine answers by Discogs release id. A record appears once in the
  list, however many frames it is in.
  - A `geometry` answer adds the record right away.
  - An `appearance` answer adds it once a second frame within the next
    few frames agrees (as in `FrameScanner`'s vote window).
- For each record, keep the frame and corners where it was seen best
  (most cover area in frame). The row thumbnail comes from that.
- For each kept frame, keep its outlines for the strip.
- If the server cannot be reached at all (first frames all fail), stop
  and show "Can't reach the recognition service. Check your connection
  and try again." If only some frames fail, carry on and mention the
  skipped stretch like a blurry one.

### Progress screen

- "Looking for records… 9 found", a progress bar for the share of the
  video done, covers appearing as they are found, and **Cancel**.
- Cancel stops sampling and drops pending requests. It asks "Stop and
  review the 9 found so far?" with *Review* and *Discard*.
- Leaving the screen (back gesture) behaves like Cancel then Discard,
  after the same question.
- Keep the screen awake while processing.

### Result screen

```
┌─────────────────────────────────┐
│ 14 records found   ☑ Select all │
│ ☑ [art] Rumours · Fleetwood Mac │
│ ☑ [art] Blue Train · Coltrane   │
│ ☐ [art] Nevermind · Nirvana     │
│        Already in My Collection │
│ …                               │
│ ⚠ Some records may be missing   │
│   [What we saw]  [Scan it] [Search]
├─────────────────────────────────┤
│ Into: [My Collection ▾]         │
│      [ Add 13 selected ]        │
└─────────────────────────────────┘
```

- Each row: our catalogue cover (`AlbumArt`), title, artist, year, and
  a checkbox. `/scans` returns only release id, title, artist, year and
  corners, so the catalogue cover comes from the release metadata
  fetched for each record as it is found. Until that loads, or if it
  fails, the row shows the cover cut out of the best frame (as the live
  results panel does). Tapping the row toggles the checkbox. Album details can
  be opened from the row (long press or an info icon, builder's call).
- **Select all** ticks every row that is not already in the chosen
  collection. It turns into **Clear** when all of those are ticked.
- **Already in <collection>** rows start unticked and cannot be
  ticked. They update when the user changes the target collection.
- **Into:** a collection picker. Defaults to the user's first
  collection. If the user has no collection, it offers to create one
  named "My Collection" (reuse the create-list dialog in
  `list_dialogs.dart`). The picker also ends with **New collection…**,
  which opens the same dialog and selects the new collection.
- Bottom button: **Add all** when every addable row is ticked,
  **Add N selected** otherwise, disabled at 0.
- The missing-records message is always shown: "Don't see a record? It
  may not be in our database yet, or it went by too fast." Below it,
  **What we saw**, **Scan it** and **Search**, plus any blurry or
  skipped stretches.
- **Scan it** opens single-cover capture and runs it through the
  existing identify flow (`AppNav.identify`), which already handles
  candidate selection for unsure matches. **Search** opens manual
  search. A record found either way is added to this list already
  ticked (or marked "Already in…"), and the user returns to the result
  screen.
- No records found at all: an empty state with the same message and
  buttons, and "Try filming closer and slower."

### What we saw

- A horizontal strip of the kept frames (blurry windows shown greyed
  with their timestamp). Selecting one shows it large, with recognised
  records outlined and labelled.
- Tapping inside an outline scrolls the list to that record.
- Tapping outside any outline crops a region around the tap point and
  sends it through `AppNav.identify(imagePath: crop)`, the same flow as
  a gallery photo, so unsure matches get the usual candidate choice. A
  match is added
  to the list ticked. No match opens Search, showing the crop for
  reference. The crop is the smallest cover outline the phone's cover
  detector finds around the tap (flattened), or else a square as tall as
  the frame's shorter side, centred on the tap. (The first version used a
  square the size of the largest outline in the frame, which Emre found
  too small on the phone.)

### Adding

- Adds every ticked record to the chosen collection as owned, format
  `MediaFormat.vinyl`, through a new `LibraryStore.addAlbums` that adds
  many entries with one `notifyListeners` and returns added and skipped
  counts.
- Records are turned into `Album`s the same way live matches are
  (`RecognitionSession._albumFor`, metadata from the release
  repository). Metadata that fails to load must not block adding: fall
  back to the title, artist and cover returned by `/scans`.
- Afterwards: a confirmation, "Added 13 records to My Collection · 1
  was already there", which opens that collection.

## Testing

- Unit tests for the sampler logic (window choice, blurry stretches)
  with a fake frame source.
- Unit tests for combining answers (geometry vs appearance votes,
  dedupe by release id, best-frame choice) with a fake `FrameScanApi`.
- `LibraryStore.addAlbums`: added and skipped counts, one notify.
- Widget tests for the result screen: select all / clear, button
  label, already-in rows reacting to the collection picker, empty
  state.
- A replay-style test over the shop clips (frames already extracted by
  `backend/scripts/prepare_replay_frames.py`) against the real server,
  checking that the found list matches the albums in each clip with 0
  wrong.
- Manual test on Emre's iPhone and an Android device with a real shelf
  video, including a portrait and a landscape video.

## Left to the builder

- Platform channel naming and the exact native code.
- Candidates per window, the blur threshold, and the appearance vote
  window, calibrated on the shop clips.
- How the crop for tap-to-identify is chosen.
- Exact copy and styling (UI styling is Oliver's area, so keep the
  screens plain and close to existing widgets).
- How album details open from a row.

## Results (2026-11-29)

Replay of the five shop clips (IMG_6445–6449, 11 to 23 s each, filmed
handheld in a record shop) through `VideoImportSession`, with frames
extracted by `backend/scripts/extract_video_frames.py` and the local
server on port 8001 (5k index plus the shop references):

| Clip | Records found | Time |
| --- | --- | --- |
| IMG_6445 | 3 | 4.3 s |
| IMG_6446 | 3 | 3.9 s |
| IMG_6447 | 8 | 2.8 s |
| IMG_6448 | 2 | 8.0 s |
| IMG_6449 | 6 | 6.7 s |

- 22 records, checked by eye against each record's crop: 0 wrong. Two
  albums (Rosalía's LUX and the Rolling Stones' Foreign Tongues) appear
  twice because the server's index holds each under two ids, a shop
  reference and a Discogs release. That is an index issue, not an app one.
- Morning Glory (IMG_6448) is still missed, as in S3-03 rounds 3 and 4:
  it is only ever seen motion-blurred and cut off by the frame edge.
- Times are on the Mac against a local server, without phone Wi-Fi
  latency. The 2 requests in flight kept every clip well under the
  expected minute.
- **Blur threshold:** the starting value of 30 never fired. Whole-frame
  sharpness on these clips is 84 to 136 for smeared walking frames, 350
  and up for readable ones, and 800 to 3000 for sharp shelves. The
  default is now 150. At 150 and at 300 the same 22 records were found.
  None of the blurry runs in these clips lasts 1 s, so none is reported.
- **Best frame:** the first version counted the part of a cover outside
  the frame, which gave smeared crops for covers cut by the frame edge.
  It now counts only the area inside the frame, as the design says.
- **Android frames (2026-11-30):** on the Pixel 9 emulator (API 37),
  test clips stored at 1280x720 with rotation 0, 90, 180 and 270 now all
  come back upright at 960 px on the long side. Before the fix, portrait
  clips came back at 304x540 and 180° clips came back upside down,
  because the retriever already turns frames and the app turned them a
  second time.
- Not yet done: the device check on a phone (portrait and landscape
  video, screen staying awake, a 2:05 video, airplane mode halfway, Add).
