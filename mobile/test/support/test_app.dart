import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:jamscan/app.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/data/cover_cache.dart';
import 'package:jamscan/services/camera_capture_service.dart';
import 'package:jamscan/services/catalog_service.dart';
import 'package:jamscan/services/catalogue_api.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/gallery_import_service.dart';
import 'package:jamscan/services/live_scanner.dart';
import 'package:jamscan/services/recognition_service.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/services/streaming_service.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/library_store.dart';
import 'package:jamscan/state/history_store.dart';
import 'package:jamscan/state/recognition_session.dart';
import 'package:jamscan/state/settings_controller.dart';
import 'package:jamscan/state/preview_player.dart';
import 'package:jamscan/state/video_import_session.dart';

import 'fake_video_frames.dart';

/// Camera service that never touches the platform.
class FakeCamera extends CameraCaptureService {
  CameraCaptureResult result = const CameraCaptureResult(
    CameraCaptureStatus.cancelled,
  );

  Completer<CameraCaptureResult>? pending;
  int captureCalls = 0;
  int settingsCalls = 0;

  @override
  Future<CameraCaptureResult> capture() async {
    captureCalls++;
    final pending = this.pending;
    return pending == null ? result : await pending.future;
  }

  @override
  Future<CameraCaptureResult?> recoverLostCapture() async => null;

  @override
  Future<bool> openSettings() async {
    settingsCalls++;
    return true;
  }
}

class FakeGallery extends GalleryImportService {
  GalleryImportResult result = const GalleryImportResult(
    GalleryImportStatus.cancelled,
  );
  GalleryImportResult videoResult = const GalleryImportResult(
    GalleryImportStatus.cancelled,
  );
  int videoCalls = 0;

  @override
  Future<GalleryImportResult> importImage() async => result;

  @override
  Future<GalleryImportResult> importVideo() async {
    videoCalls++;
    return videoResult;
  }
}

/// A captured photo whose file does not exist, so covers fall back to the
/// placeholder without loading anything.
const testPhotoPath = '/nonexistent/jamscan-test-cover.jpg';

CameraCaptureResult capturedPhoto() {
  return CameraCaptureResult(
    CameraCaptureStatus.captured,
    photo: XFile(testPhotoPath),
  );
}

/// Dependencies with fakes and fast mocks. Autoplay is off so no preview
/// audio starts unless a test requests it.
AppDependencies testDependencies({
  bool signedIn = false,
  AuthController? auth,
  LibraryStore? library,
  HistoryStore? history,
  FakeCamera? camera,
  FakeGallery? gallery,
  List<RecognitionOutcomeKind> script = const [RecognitionOutcomeKind.match],
  Duration stepDelay = const Duration(milliseconds: 10),
  CatalogService? catalog,
  LiveScanner? liveScanner,
  PreviewPlayer? player,
  StreamingService? streaming,
  RecognitionSession? session,
  RecognitionService? recognition,
  ReleaseDetailsService? releaseDetails,
  FakeVideoFrames? videoFrames,
  FrameScanApi? frameScan,
  CatalogueApi? catalogueAdditions,
  CoverCache? covers,
}) {
  final frames = videoFrames ?? FakeVideoFrames();
  final scan = frameScan ?? ScriptedScanApi();
  return AppDependencies(
    library: library,
    history: history,
    videoFrames: frames,
    screenWake: frames,
    frameScan: scan,
    catalogueAdditions: catalogueAdditions ?? const NoCatalogueApi(),
    // Sharpness and cover crops run in isolates in the app, which never
    // finish under the widget tester's fake clock.
    videoImport: (deps) => VideoImportSession(
      frames: frames,
      api: scan,
      details: deps.releaseDetails,
      wake: frames,
      sampler: fakeSampler(frames),
      cropper: (_, _) async => null,
    ),
    player: player,
    streaming: streaming,
    liveScanner: liveScanner ?? UnavailableLiveScanner(),
    session: session,
    releaseDetails: releaseDetails,
    auth: auth ?? AuthController.mock(signedInAsDemo: signedIn),
    camera: camera ?? FakeCamera(),
    gallery: gallery ?? FakeGallery(),
    recognition:
        recognition ??
        MockRecognitionService(script: script, stepDelay: stepDelay),
    catalog:
        catalog ??
        MockCatalogService(latency: const Duration(milliseconds: 10)),
    settings: SettingsController(autoplayTopTrack: false),
    // No plugin folder in widget tests: covers come from the network.
    covers: covers ?? CoverCache.disabled(),
  );
}

/// Pumps the whole app on a 360 x 800 phone screen.
Future<AppDependencies> pumpApp(
  WidgetTester tester, {
  AppDependencies? dependencies,
}) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);

  final deps = dependencies ?? testDependencies();
  await tester.pumpWidget(JamScanApp(dependencies: deps));
  await tester.pumpAndSettle();
  return deps;
}

/// Taps a widget by key and waits for animations to finish.
Future<void> tapKey(WidgetTester tester, String key) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(Key(key)));
  await tester.pumpAndSettle();
}

/// Uses manual search from the camera page to show [title] as a result.
Future<void> showResultViaSearch(
  WidgetTester tester, {
  required String query,
  required String title,
}) async {
  await tapKey(tester, 'capture.search');
  await tester.enterText(find.byKey(const Key('search.field')), query);
  await tester.pumpAndSettle();
  await tester.tap(find.text(title));
  await tester.pumpAndSettle();
}

/// Finds [text] inside the result card on the camera page.
Finder inResultCard(String text) {
  return find.descendant(
    of: find.byKey(const Key('scan.resultCard')),
    matching: find.text(text),
  );
}

/// Waits until any snack bar has been dismissed.
Future<void> waitForSnackBarToClose(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}
