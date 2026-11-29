# Video Import Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let a signed-in user pick a short shelf video, find every known record in it, review them in a checkbox list, and add the ticked ones to a collection as owned vinyl.

**Architecture:** Native code (iOS `AVAssetImageGenerator`, Android `MediaMetadataRetriever`) behind one method channel returns exact video frames as upright JPEGs. A pure-Dart sampler keeps the sharpest frame per 500 ms window, a `VideoImportSession` sends those to the existing `POST /scans` (2 in flight) and tallies answers by release id, and two new screens show progress, the review list and "what we saw".

**Tech Stack:** Flutter 3.47.5 / Dart, ChangeNotifier + AppScope, `image` package, `image_picker` (`pickVideo`), Swift and Kotlin platform channel. No new packages, no server changes.

**Spec:** `docs/superpowers/specs/2026-11-29-video-import-design.md`

## Global Constraints

- Branch `feature/video-import`, cut from `feature/S3-03-live-recognition-tuning` (`/scans` is not on `main`).
- Flutter is not on PATH: run tests as `cd mobile && ~/development/flutter/bin/flutter test <path>`.
- No new pub packages. Method channel name: `jamscan/video`. iOS code goes in `ios/Runner/AppDelegate.swift`, so `project.pbxproj` is not edited.
- No backend changes. Frames go to `POST /scans` through the existing `FrameScanApi`.
- Maximum video length 2 minutes. Copy: `This video is longer than 2 minutes. Trim it or film your shelf in parts.`
- Unreadable video copy: `Could not read this video.`
- Server unreachable copy: `Can't reach the recognition service. Check your connection and try again.`
- Missing-records copy, always shown on the result screen: `Don't see a record? It may not be in our database yet, or it went by too fast.`
- Empty result extra line: `Try filming closer and slower.`
- Frames: 500 ms window (2 per second), uploaded at most 960 px on the longer side, JPEG.
- 2 `/scans` requests in flight. A failed frame is retried once, then counted as skipped.
- Imported entries are owned, `MediaFormat.vinyl`, never ghosts.
- An import only adds. Nothing is removed from any list.
- Commits only with Emre's OK, and never with Co-Authored-By or "Generated with" lines.

## Review Focus

1. **Portrait and landscape videos.** A phone video carries its rotation as metadata. Frames must come out upright or `/scans` finds nothing. Pinned by the device check in Task 9 (portrait and landscape clip).
2. **Connection drops halfway through.** The import keeps the records already found and names the skipped stretch. It must not end as "unavailable". Pinned by `partial failures become a skipped stretch` in Task 5.
3. **Changing the target collection after unticking rows.** "Already in" rows must follow the new collection, and rows the user unticked must stay unticked. Pinned by `switching collection updates already-in rows` in Task 7.
4. **The same album found twice** (in the video and again through Scan it, Search or a tap on a frame) must not give two rows. Pinned by `addExtra ignores an album already listed` in Task 5.
5. **Very short videos** (under one window) still give one window and a result. Pinned by `a video shorter than a window gives one window` in Task 3.

---

### Task 1: Bulk add to a collection

**Files:**
- Modify: `mobile/lib/state/library_store.dart`
- Test: `mobile/test/state/library_store_test.dart` (create)

**Interfaces:**
- Produces: `TransferResult LibraryStore.addAlbums({required String listId, required List<Album> albums, required MediaFormat format})`. `transferred` = added, `skipped` = already in the list or repeated within `albums`. Calls `notifyListeners` once. Returns `(0, 0)` for a missing list.

- [ ] **Step 1: Write the failing tests**

Use a signed-in non-demo `AuthController` so the store starts empty (see how `test/screens/library_test.dart` signs in).

```dart
test('addAlbums adds owned entries and skips duplicates', () {
  final id = store.createList('Shelf', ListKind.collection);
  store.addAlbum(listId: id, album: rumours, format: MediaFormat.cd);
  var notifications = 0;
  store.addListener(() => notifications++);

  final result = store.addAlbums(
    listId: id,
    albums: [rumours, blueTrain, blueTrain],
    format: MediaFormat.vinyl,
  );

  expect(result.transferred, 1);
  expect(result.skipped, 2);
  expect(notifications, 1);
  final entry = store.listById(id)!.entries.firstWhere((e) => e.album.id == blueTrain.id);
  expect(entry.format, MediaFormat.vinyl);
  expect(entry.isGhost, isFalse);
});

test('addAlbums on a missing list does nothing', () {
  final result = store.addAlbums(listId: 'nope', albums: [rumours], format: MediaFormat.vinyl);
  expect((result.transferred, result.skipped), (0, 0));
});
```

`rumours` / `blueTrain` come from `MockCatalog`.

- [ ] **Step 2: Run them, expect failure** (`addAlbums` not defined)

`cd mobile && ~/development/flutter/bin/flutter test test/state/library_store_test.dart`

- [ ] **Step 3: Implement `addAlbums`** next to `addAlbum`. New entries go in front, newest first, like `addAlbum`, with one `_replace` call.

- [ ] **Step 4: Run the tests, expect PASS**

- [ ] **Step 5: Commit** `feat(video-import): add albums to a collection in bulk`

---

### Task 2: Native video frames channel

**Files:**
- Create: `mobile/lib/services/video_frames.dart`
- Modify: `mobile/ios/Runner/AppDelegate.swift`
- Modify: `mobile/android/app/src/main/kotlin/com/jamscan/jamscan/MainActivity.kt`
- Test: `mobile/test/services/video_frames_test.dart`

**Interfaces:**
- Produces:
  ```dart
  abstract interface class VideoFrameSource {
    /// Null when the video cannot be opened.
    Future<Duration?> duration(String path);
    /// Upright JPEG of the exact frame at [at], at most [maxSide] px on
    /// its longer side. Null when that frame cannot be read.
    Future<Uint8List?> frameAt(String path, Duration at, {int maxSide = 960});
  }
  abstract interface class ScreenWake { Future<void> keepAwake(bool on); }
  class PlatformVideoFrames implements VideoFrameSource, ScreenWake {
    PlatformVideoFrames([MethodChannel channel = const MethodChannel('jamscan/video')]);
  }
  ```
- Channel methods: `duration {path}` → `int` ms or `null`. `frameAt {path, ms, maxSide}` → `Uint8List` or `null`. `keepAwake {on}` → `null`. A `PlatformException` from `duration`/`frameAt` maps to `null`.

- [ ] **Step 1: Write the failing test.** Use `TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler` on the channel:

```dart
test('frameAt sends path, ms and maxSide', () async {
  late MethodCall call;
  handler = (c) async { call = c; return Uint8List.fromList([1, 2]); };
  final bytes = await frames.frameAt('/v.mov', const Duration(milliseconds: 1250));
  expect(call.method, 'frameAt');
  expect(call.arguments, {'path': '/v.mov', 'ms': 1250, 'maxSide': 960});
  expect(bytes, [1, 2]);
});
test('duration maps ms to a Duration and errors to null', ...);   // 61500 -> 61.5 s; PlatformException -> null
test('keepAwake sends on', ...);                                     // {'on': true}
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement `PlatformVideoFrames`.**
- [ ] **Step 4: Implement iOS** in `AppDelegate.didInitializeImplicitFlutterEngine`: take `engineBridge.pluginRegistry.registrar(forPlugin: "JamscanVideo")` and create a `FlutterMethodChannel(name: "jamscan/video", binaryMessenger: registrar.messenger())`. Work on a background `DispatchQueue` and reply on main.
  - `duration`: `AVURLAsset(url:)`, load duration, return ms. Return `nil` if there is no video track.
  - `frameAt`: `AVAssetImageGenerator` with `appliesPreferredTrackTransform = true`, `requestedTimeToleranceBefore/After = .zero`, `maximumSize = CGSize(maxSide, maxSide)`. JPEG with `UIImage.jpegData(compressionQuality: 0.9)`. Return `nil` on error.
  - `keepAwake`: `UIApplication.shared.isIdleTimerDisabled = on` on main.
- [ ] **Step 5: Implement Android** in `MainActivity.configureFlutterEngine`: `MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jamscan/video")`, a single-thread executor, and reply through `Handler(Looper.getMainLooper())`.
  - `duration`: `MediaMetadataRetriever.METADATA_KEY_DURATION`. Return `null` if there is no video.
  - `frameAt`: `OPTION_CLOSEST`. Use `getScaledFrameAtTime` on API 27+, otherwise `getFrameAtTime` + `Bitmap.createScaledBitmap`. JPEG quality 90. If `METADATA_KEY_VIDEO_ROTATION` is non-zero and the bitmap is not already turned, rotate it with a `Matrix` (check on device in Task 9).
  - `keepAwake`: add or clear `WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON` on the UI thread.
  - Always `release()` the retriever.
- [ ] **Step 6: Run the Dart tests, expect PASS.** Build both platforms to catch native compile errors: `flutter build apk --debug` and `flutter build ios --debug --no-codesign`.
- [ ] **Step 7: Commit** `feat(video-import): read exact video frames on iOS and Android`

---

### Task 3: Frame sampler

**Files:**
- Create: `mobile/lib/vision/video_sampler.dart`
- Modify: `mobile/lib/vision/gray_image.dart` (add `GrayImage.fromImage`)
- Test: `mobile/test/vision/video_sampler_test.dart`

**Interfaces:**
- Consumes: `VideoFrameSource` (Task 2), `sharpness(GrayImage)` in `optical_flow.dart`.
- Produces:
  ```dart
  class SampledFrame { const SampledFrame(this.at, this.jpeg, this.sharpness); final Duration at; final Uint8List jpeg; final double sharpness; }
  class SampleWindow { const SampleWindow(this.start, [this.frame]); final Duration start; final SampledFrame? frame; bool get blurry => frame == null; }
  class BlurryStretch { const BlurryStretch(this.start, this.end); final Duration start, end; }
  typedef SharpnessMeasure = Future<double> Function(Uint8List jpeg);
  class VideoSampler {
    VideoSampler(this.source, {this.window = const Duration(milliseconds: 500), this.candidates = 2, this.minSharpness = 30, SharpnessMeasure? measure});
    Stream<SampleWindow> sample(String path, Duration length);
  }
  double jpegSharpness(Uint8List jpeg);   // decode, grey at 320 px longer side, sharpness()
  List<BlurryStretch> blurryStretches(List<SampleWindow> windows, Duration window, {Duration minLength = const Duration(seconds: 1)});
  factory GrayImage.fromImage(img.Image image, {int maxSide = 320});
  ```
- Candidate times in window `k`: `start + window * (i + 0.5) / candidates` for `i` in `0..candidates-1`, dropping times `>= length`. If that leaves none, use `start`.
- The default `measure` is `(jpeg) => Isolate.run(() => jpegSharpness(jpeg))`.
- A window is blurry (`frame == null`) when no candidate could be read or the sharpest is below `minSharpness`. `minSharpness` 30 is a starting value. Calibrate it in Task 9.
- `blurryStretches` merges consecutive blurry windows into `[first.start, last.start + window)` and keeps those at least `minLength` long.

- [ ] **Step 1: Write the failing tests** with a fake `VideoFrameSource` that records requested times and returns `Uint8List.fromList([ms ~/ 100])`, plus a `measure` reading a sharpness table keyed by that byte:

```dart
test('one window per 500 ms, two candidates each', ...);          // length 2 s -> starts 0,500,1000,1500; requested 125,375,625,...
test('keeps the sharpest candidate', ...);                          // window 0: 125 ms -> 40, 375 ms -> 90 => frame.at == 375 ms
test('a window below minSharpness is blurry', ...);                 // both 10 -> frame null
test('unreadable frames are skipped, all unreadable is blurry', ...);
test('a video shorter than a window gives one window', ...);        // length 300 ms -> 1 window, times 125 only (375 >= 300 dropped)
test('blurryStretches merges and drops short ones', ...);           // blurry at 1000,1500,2000 and 3000 -> [BlurryStretch(1000 ms, 2500 ms)]
test('jpegSharpness ranks a sharp checkerboard above its blurred copy', ...);  // build with package:image, encodeJpg
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement** `GrayImage.fromImage` (luminance, area-downscaled to `maxSide`), `jpegSharpness`, `VideoSampler.sample` (windows in order, one candidate request at a time) and `blurryStretches`.
- [ ] **Step 4: Run, expect PASS.**
- [ ] **Step 5: Commit** `feat(video-import): keep the sharpest frame of every half second`

---

### Task 4: Tallying answers across frames

**Files:**
- Create: `mobile/lib/vision/record_tally.dart`
- Test: `mobile/test/vision/record_tally_test.dart`

**Interfaces:**
- Consumes: `ScanCover`, `ScanMethod` (`services/frame_scan_api.dart`), `ApiCandidate`, `polygonArea` (`vision/geometry.dart`).
- Produces:
  ```dart
  class Sighting { const Sighting(this.frame, this.corners); final int frame; final List<Point2> corners; double get area => polygonArea(corners); }
  class RecordTally {
    RecordTally({this.voteWindow = 3});
    /// Answers for kept frame [frame] (0-based, in video order; answers may
    /// arrive out of order). Returns releases confirmed for the first time.
    List<ApiCandidate> add(int frame, List<ScanCover> covers);
    bool isConfirmed(String releaseId);
    /// Largest-area sighting of a confirmed release, including the earlier
    /// appearance sighting that confirmed it.
    Sighting? best(String releaseId);
    /// Confirmed covers seen in [frame], for the "what we saw" strip.
    List<ScanCover> coversIn(int frame);
  }
  ```
- Confirmation: a `geometry` cover confirms at once. An `appearance` cover confirms when another `appearance` or `geometry` sighting of the same release exists in a frame `f` with `0 < |f - frame| <= voteWindow`.

- [ ] **Step 1: Write the failing tests**

```dart
test('a geometry answer confirms at once', ...);                         // add(0,[geo(rumours)]) == [rumours]
test('an appearance answer needs a second nearby frame, in any order', ...); // add(5,[app(x)]) == []; add(3,[app(x)]) == [x]
test('appearance answers far apart do not confirm', ...);                 // frames 1 and 9 -> never confirmed
test('a confirmed release is reported once', ...);                        // geo in frames 0 and 1 -> second add returns []
test('best is the largest sighting', ...);                                // small quad frame 0, big quad frame 4 -> best.frame == 4
test('coversIn leaves out unconfirmed covers', ...);                      // lone appearance in frame 2 -> coversIn(2) is empty
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement `RecordTally`.** Keep every sighting per release id, with its method.
- [ ] **Step 4: Run, expect PASS.**
- [ ] **Step 5: Commit** `feat(video-import): combine scan answers across video frames`

---

### Task 5: Import session

**Files:**
- Create: `mobile/lib/state/video_import_session.dart`
- Test: `mobile/test/state/video_import_session_test.dart`
- Create: `mobile/test/support/fake_video_frames.dart` (fake `VideoFrameSource` + `ScreenWake`, reused by Tasks 6 to 8)

**Interfaces:**
- Consumes: `VideoFrameSource`, `ScreenWake` (Task 2), `VideoSampler`, `SampleWindow`, `blurryStretches` (Task 3), `RecordTally` (Task 4), `FrameScanApi`, `ReleaseDetailsService.details`, `albumFromCandidate`, `flattenCorners`, `ImageSource`, `encodeCrop` (`vision/cover_crop.dart`).
- Produces:
  ```dart
  enum VideoImportPhase { idle, tooLong, unreadable, running, unavailable, done }
  enum ProblemKind { blurry, skipped }
  class ImportProblem { const ImportProblem(this.kind, this.start, this.end); final ProblemKind kind; final Duration start, end; }
  class SeenFrame { final int index; final Duration at; final Uint8List? jpeg; bool get blurry => jpeg == null; }
  class FoundRecord {
    final String releaseId;
    Album album;          // albumFromCandidate first, replaced by details when they load
    Uint8List? crop;      // cover cut from the best frame; null for extras
    final bool fromVideo;
  }
  class VideoImportSession extends ChangeNotifier {
    VideoImportSession({required VideoFrameSource frames, required FrameScanApi api,
      required ReleaseDetailsService details, ScreenWake? wake, VideoSampler? sampler,
      this.maxLength = const Duration(minutes: 2), this.maxInFlight = 2});
    VideoImportPhase get phase;
    double get progress;                    // 0..1, share of windows answered or blurry
    List<FoundRecord> get records;          // in order found
    List<SeenFrame> get frames;             // one per window, in video order
    List<ImportProblem> get problems;       // blurry stretches + merged skipped windows, by start
    List<ScanCover> coversIn(int frameIndex);
    Future<void> start(String path);        // completes in tooLong/unreadable/unavailable/done
    void cancel();                          // stops sampling, ignores pending answers, phase -> done
    bool addExtra(Album album);             // false if a record with album.id is listed
  }
  ```
- Rules:
  - `duration == null` gives `unreadable`. `duration > maxLength` gives `tooLong`. Neither calls `/scans`.
  - `keepAwake(true)` at the start of `running`. `keepAwake(false)` on every way out.
  - A window's frame is sent at most twice. After two failures it becomes a `skipped` problem for `[start, start + window)`, and adjacent skipped windows merge. Skipped windows are reported at any length.
  - If the first 3 sent frames all fail twice and nothing has succeeded, stop with `unavailable`.
  - When `RecordTally.add` confirms a release: add a `FoundRecord` with `albumFromCandidate`, crop it from the best sighting's frame (decode + `flattenCorners` + `encodeCrop`, in `Isolate.run`), and fetch details with `details.details(release)`. On an exception, keep the fallback album.
  - At `done`: recompute the crop for records whose best sighting moved to another frame.

- [ ] **Step 1: Write the failing tests** with `FakeVideoFrames` (configurable duration and per-ms bytes), a scripted `FrameScanApi` keyed by the frame's byte, and a fake `ReleaseDetailsService`. Inject `VideoSampler(frames, measure: (_) async => 100)`.

```dart
test('a video longer than 2 minutes is refused before scanning', ...);   // 121 s -> tooLong, api calls 0
test('an unreadable video is reported', ...);                             // duration null -> unreadable
test('finds each record once and finishes', ...);                         // rumours in two windows -> records.length 1, progress 1.0, phase done
test('details replace the fallback album; failures keep it', ...);
test('never more than 2 requests in flight', ...);                        // completer-based api, track max concurrent
test('a frame that fails once is retried', ...);                          // throw then succeed -> no problems
test('partial failures become a skipped stretch', ...);                   // window 1000 ms fails twice -> ImportProblem(skipped, 1000 ms, 1500 ms), other records kept, phase done
test('stops as unavailable when the service is down from the start', ...); // api always throws -> unavailable, records empty
test('cancel keeps found records and stops scanning', ...);
test('addExtra ignores an album already listed', ...);                    // addExtra(rumoursAlbum) after video found rumours -> false, records.length 1
test('keeps the screen awake only while running', ...);                   // wake calls [true, false]
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement `VideoImportSession`.** Sampling feeds a queue. Up to `maxInFlight` workers take from it, so the sampler stays ahead of the network.
- [ ] **Step 4: Run, expect PASS.**
- [ ] **Step 5: Commit** `feat(video-import): run a shelf video through frame recognition`

---

### Task 6: Entry points and wiring

**Files:**
- Modify: `mobile/lib/services/gallery_import_service.dart` (`importVideo`)
- Modify: `mobile/lib/app_scope.dart` (`videoFrames`, `frameScan`, `newVideoImport`)
- Modify: `mobile/lib/routing/app_routes.dart`, `mobile/lib/routing/app_navigation.dart`, the route switch in `AppRouter.onGenerateRoute`
- Create: `mobile/lib/screens/video_import/start_video_import.dart`
- Modify: `mobile/lib/screens/scan/scan_screen.dart` (gallery button → Photo / Video sheet)
- Modify: `mobile/lib/screens/library/library_screen.dart` (empty-state button)
- Modify: `mobile/test/support/test_app.dart` (`FakeGallery.videoResult`), `mobile/test/gallery_import_screen_test.dart` (tap `Photo` after the gallery button)
- Test: `mobile/test/screens/video_import_entry_test.dart`

**Interfaces:**
- Consumes: `VideoImportSession` (Task 5), `PlatformVideoFrames` (Task 2).
- Produces:
  - `Future<GalleryImportResult> GalleryImportService.importVideo()`, using `pickVideo(source: ImageSource.gallery)`.
  - `AppDependencies({..., VideoFrameSource? videoFrames, ScreenWake? screenWake, FrameScanApi? frameScan})`, plus `late final FrameScanApi frameScan` (the one `CameraLiveScanner` now receives) and `VideoImportSession newVideoImport()`.
  - `AppRoutes.videoImport = '/import/video'`, `class VideoImportArgs { const VideoImportArgs(this.path); final String path; }`, and `static Future<void> AppNav.importVideo(BuildContext context, String path)`. The route builds `VideoImportScreen(path:)` (Task 7). Until then, use a placeholder `Scaffold` so this task compiles on its own.
  - `Future<void> startVideoImport(BuildContext context)`. For a guest, call `showSignInPrompt(context, title: 'Sign in to import your shelf')` and stop unless they signed in. Then pick. Cancelled does nothing. Failed shows a snackbar `Could not import the video. Please try again.` Selected calls `AppNav.importVideo`.

- [ ] **Step 1: Write the failing widget tests**

```dart
testWidgets('gallery button offers Photo and Video', ...);
testWidgets('Photo keeps the photo import flow', ...);                  // existing behaviour after tapping 'Photo'
testWidgets('a guest choosing Video sees the sign-in prompt', ...);      // 'Sign in to import your shelf'
testWidgets('a picked video opens the import screen', ...);              // signed in, FakeGallery.videoResult selected -> route '/import/video'
testWidgets('empty library offers Import a shelf video', ...);
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement.** The sheet is a `showModalBottomSheet` with two `ListTile`s (`Icons.photo_outlined` "Photo", `Icons.video_library_outlined` "Video"). The empty-state button is an `OutlinedButton.icon` labelled `Import a shelf video`, placed after "Scan an album".
- [ ] **Step 4: Update `gallery_import_screen_test.dart`** to tap `Photo`, then run the full suite: `flutter test`. Expect all PASS.
- [ ] **Step 5: Commit** `feat(video-import): start a shelf video import from scan and library`

---

### Task 7: Progress and result screen

**Files:**
- Create: `mobile/lib/screens/video_import/video_import_screen.dart`
- Create: `mobile/lib/screens/video_import/import_selection.dart`
- Modify: `mobile/lib/routing/app_navigation.dart` / router (replace the Task 6 placeholder)
- Test: `mobile/test/screens/video_import_screen_test.dart`, `mobile/test/screens/import_selection_test.dart`

**Interfaces:**
- Consumes: `VideoImportSession`, `FoundRecord`, `ImportProblem` (Task 5), `LibraryStore.addAlbums` (Task 1), `AppDependencies.newVideoImport` (Task 6), `AlbumArt`, `showListNameDialog`, `AppNav.openAlbum/openList/search/identify`, `CameraCaptureService.capture`.
- Produces:
  ```dart
  class VideoImportScreen extends StatefulWidget { const VideoImportScreen({super.key, required this.path}); }
  /// Ticked = every record not in the target and not unticked by the user.
  class ImportSelection {
    ImportSelection();
    final Set<String> unticked;
    bool isTicked(String id, {required bool alreadyIn});
    void toggle(String id);
    void selectAll();                          // clears unticked
    void clear(Iterable<String> addableIds);   // unticks all addable
  }
  String addButtonLabel({required int ticked, required int addable});
  // ticked == addable && ticked > 0 -> 'Add all'; ticked == 0 -> 'Add selected' (disabled); else 'Add $ticked selected'
  ```
  Keeping the user's unticked set (instead of a ticked set) makes rows follow a collection change without a special case.
- Screen behaviour (spec, "Progress screen" and "Result screen"):
  - **Running:** `Looking for records… N found`, `LinearProgressIndicator(value: progress)`, a wrap of found crops, a **Cancel** button. Cancel and back (`PopScope(canPop: false)` while running) ask `Stop and review the N found so far?` with **Review** (`cancel()`, then show the result) and **Discard** (`cancel()`, then pop). Dismissing the dialog carries on.
  - **tooLong / unreadable / unavailable:** the exact copy from Global Constraints and a **Back** button.
  - **Done:** header `N records found` with **Select all** / **Clear**. Each row shows a checkbox, `AlbumArt` (or `Image.memory(crop)` while the album has no cover URL), the title, and `artist · year`. A row in the target shows `Already in <name>` and is disabled. An info icon opens album details. Then the missing-records copy with **What we saw** (Task 8, disabled until then), **Scan it** and **Search**. Problem lines read `m:ss to m:ss was too blurry` and `m:ss to m:ss couldn't be checked`.
  - Bottom bar: `Into:` with a `DropdownButton` of collections (default: the first). With no collection, a `Create collection` button opens `showListNameDialog(context, kind: ListKind.collection, lockKind: true)` and creates it. Then the add button.
  - **Add:** `addAlbums(format: MediaFormat.vinyl)` with the ticked albums. Pop, then `AppNav.openList`, with a snackbar `Added N record(s) to <name>` plus ` · K was/were already there`, where K = already-in rows + `skipped`.
  - **Scan it:** `camera.capture()`, then `AppNav.identify(imagePath:)`. `matched` calls `addExtra`. `searchManually` opens Search (below).
  - **Search:** `AppNav.search` then `addExtra`.
  - **0 records:** `No records found`, the missing-records copy, `Try filming closer and slower.`, and the same buttons.

- [ ] **Step 1: Write the failing tests**

```dart
test('addButtonLabel', () {
  expect(addButtonLabel(ticked: 3, addable: 3), 'Add all');
  expect(addButtonLabel(ticked: 2, addable: 3), 'Add 2 selected');
  expect(addButtonLabel(ticked: 0, addable: 3), 'Add selected');
});
testWidgets('lists found records, all ticked, button says Add all', ...);
testWidgets('unticking one changes the button to Add N selected; Select all restores', ...);
testWidgets('switching collection updates already-in rows', ...);   // rumours in A: row disabled 'Already in A'; pick B: row ticked; a row the user unticked stays unticked
testWidgets('Add puts ticked records in the collection as vinyl and opens it', ...);  // snackbar 'Added 2 records to A · 1 was already there'
testWidgets('cancel asks to review or discard', ...);
testWidgets('too long video shows the trim message', ...);
testWidgets('no records shows the empty state with the missing-records message', ...);
testWidgets('Search adds the picked album ticked', ...);
```

Drive the screen with `AppDependencies(videoFrames: FakeVideoFrames(...), screenWake: ..., frameScan: scripted)` through `test_app.dart`.

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement `ImportSelection`, `addButtonLabel` and `VideoImportScreen`.** Use plain Material widgets that match the existing screens. Styling is Oliver's area.
- [ ] **Step 4: Run the file, then the full suite. Expect PASS.**
- [ ] **Step 5: Commit** `feat(video-import): review found records and add them to a collection`

---

### Task 8: What we saw

**Files:**
- Create: `mobile/lib/screens/video_import/what_we_saw_screen.dart`
- Modify: `mobile/lib/screens/video_import/video_import_screen.dart` (enable the button, scroll to a returned record)
- Modify: `mobile/lib/routing/app_routes.dart` (`ManualSearchArgs.referenceImagePath`), `mobile/lib/routing/app_navigation.dart` (`AppNav.search(..., String? referenceImagePath)`), `mobile/lib/screens/search/manual_search_screen.dart` (show the reference image above the results when set)
- Test: `mobile/test/screens/what_we_saw_test.dart`

**Interfaces:**
- Consumes: `VideoImportSession.frames/coversIn/addExtra` (Task 5), `pointInPolygon`, `flattenCorners`/`ImageSource`/`encodeCrop`, `AppNav.identify`, `AppNav.search`.
- Produces: `class WhatWeSawScreen extends StatelessWidget { const WhatWeSawScreen({super.key, required this.session}); }`, pushed with `MaterialPageRoute<String>`. It pops with a release id when the user taps inside an outline. `Rect cropAround(Point2 tap, List<ScanCover> covers, double aspect)` is a top-level function in that file. It returns a normalised square: side = the largest cover's bounding-box side in that frame, or 0.35 of the shorter frame side if there are none, centred on the tap and shifted to stay inside the frame.
- Layout:
  - The selected frame large (`BoxFit.contain`) with outlines and labels drawn by a `CustomPainter`.
  - Under it, a horizontal strip of every `SeenFrame`. Blurry ones are a grey tile with their `m:ss`.
  - Tap inside an outline: pop with that release id.
  - Tap elsewhere: crop with `cropAround`, write a temp JPEG, then `AppNav.identify(imagePath:)`. `matched` calls `addExtra` and shows a snackbar `Added <title> to the list`. `searchManually` calls `AppNav.search(afterFailedScan: true, referenceImagePath: crop)`, and a picked album calls `addExtra`.

- [ ] **Step 1: Write the failing tests**

```dart
test('cropAround uses the largest cover and stays in frame', ...);   // aspect 1, tap (0.95, 0.5), largest cover 0.4 wide -> Rect(0.6, 0.3, 1.0, 0.7)
test('cropAround falls back to 0.35 of the short side', ...);
testWidgets('strip shows every window, blurry ones greyed with time', ...);
testWidgets('tapping inside an outline returns its release id', ...);
testWidgets('manual search shows the reference image', ...);
```

- [ ] **Step 2: Run, expect failure.**
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run the file, then the full suite. Expect PASS.**
- [ ] **Step 5: Commit** `feat(video-import): show what the video scan saw and identify missed covers`

---

### Task 9: Calibrate on real videos and test on devices

**Files:**
- Create: `backend/scripts/extract_video_frames.py`
- Create: `mobile/test/state/video_import_replay_test.dart` (skips when frames are missing)
- Create: `mobile/test/support/directory_video_frames.dart`
- Modify: `docs/superpowers/specs/2026-11-29-video-import-design.md` (a short "Results" section)

**Interfaces:**
- `extract_video_frames.py <video>... --output mobile/build/video_frames`: for each clip, writes `<output>/<stem>/<ms>.jpg` every 100 ms. Upright (honour rotation, as `prepare_replay_frames.py` does for the -90 shop clips), 960 px longer side, plus `duration_ms.txt`.
- `DirectoryVideoFrames implements VideoFrameSource`: `frameAt` returns the nearest extracted file.
- The replay test runs `VideoImportSession` with `HttpFrameScanApi(Uri.parse(Platform.environment['JAMSCAN_API_URL']!))` over each clip folder. It prints found titles, problems and wall time, and compares against `<clip>/expected.txt` (one release id per line, written by hand) when present.

- [ ] **Step 1: Write the script and the replay test.**
- [ ] **Step 2: Run on the five shop clips (IMG_6445–6449)** against the local server on port 8001 with the 5k named index: `JAMSCAN_API_URL=http://127.0.0.1:8001/ flutter test test/state/video_import_replay_test.dart`. Expect 0 wrong records. Write down albums found per clip and the time per clip.
- [ ] **Step 3: Calibrate** `minSharpness` and `candidates` so the motion-blurred stretches are reported without dropping found albums. Change the defaults in `VideoSampler` only if the replay supports it, and record the before/after numbers.
- [ ] **Step 4: Device check on Emre's iPhone and an Android device**, with a portrait shelf video and a landscape one:
  - frames come out upright (records found in both)
  - the screen stays awake
  - a 2:05 video is refused
  - airplane mode halfway gives a skipped stretch and keeps found records
  - Add lands the records in the collection as vinyl
- [ ] **Step 5: Add a "Results" section** to `docs/superpowers/specs/2026-11-29-video-import-design.md`: replay numbers, calibration, device findings.
- [ ] **Step 6: Commit** `test(video-import): replay shop clips and record device results`
