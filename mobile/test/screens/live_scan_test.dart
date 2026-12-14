import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/live_scanner.dart';
import 'package:jamscan/state/shell_controller.dart';
import 'package:jamscan/widgets/live_camera_view.dart';

import '../support/fake_live_scanner.dart';
import '../support/test_app.dart';

void main() {
  testWidgets('the scan page starts the live camera', (tester) async {
    final live = FakeLiveScanner();

    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

    expect(live.startCalls, 1);
    // Photo mode by default (S3-01).
    expect(find.text('Frame a cover and tap the shutter'), findsOneWidget);
    expect(find.text('Tap the shutter to photograph a cover'), findsNothing);
  });

  testWidgets('the shutter photographs with the live camera', (tester) async {
    final live = FakeLiveScanner();
    final camera = FakeCamera();
    await pumpApp(
      tester,
      dependencies: testDependencies(liveScanner: live, camera: camera),
    );

    await tapKey(tester, 'capture.shutter');

    expect(live.pictureCalls, 1);
    expect(camera.captureCalls, 0);
    expect(inResultCard('Kind of Blue'), findsOneWidget);
  });

  testWidgets('falls back to the system camera without a live camera', (
    tester,
  ) async {
    final live = FakeLiveScanner(startsAs: LiveScannerState.unavailable);
    final camera = FakeCamera()..result = capturedPhoto();
    await pumpApp(
      tester,
      dependencies: testDependencies(liveScanner: live, camera: camera),
    );

    await tapKey(tester, 'capture.shutter');

    expect(live.pictureCalls, 0);
    expect(camera.captureCalls, 1);
  });

  testWidgets('a refused permission shows the camera-off page', (tester) async {
    final live = FakeLiveScanner(
      startsAs: LiveScannerState.permissionPermanentlyDenied,
    );

    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

    expect(find.text('Camera access is off'), findsOneWidget);
    expect(find.text('Open settings'), findsOneWidget);
  });

  testWidgets('allowing access after a refusal asks again', (tester) async {
    final live = FakeLiveScanner(startsAs: LiveScannerState.permissionDenied);
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));
    expect(find.text('Camera access is off'), findsOneWidget);

    live.startsAs = LiveScannerState.running;
    await tester.tap(find.text('Allow camera access'));
    await tester.pumpAndSettle();

    expect(live.accessRequests, 1);
    expect(find.text('Frame a cover and tap the shutter'), findsOneWidget);
  });

  testWidgets('leaving the scan tab stops the camera', (tester) async {
    final live = FakeLiveScanner();
    final deps = await pumpApp(
      tester,
      dependencies: testDependencies(liveScanner: live),
    );

    deps.shell.tab = AppTab.library;
    await tester.pumpAndSettle();
    expect(live.stopCalls, greaterThanOrEqualTo(1));
    expect(live.state, LiveScannerState.idle);

    deps.shell.tab = AppTab.scan;
    await tester.pumpAndSettle();
    expect(live.state, LiveScannerState.running);
  });

  testWidgets('analysis pauses while another page is on top', (tester) async {
    final live = FakeLiveScanner();
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));
    await tapKey(tester, 'scan.mode.live');
    expect(live.analysisPaused, isFalse);

    await tapKey(tester, 'capture.search');
    expect(live.analysisPaused, isTrue);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(live.analysisPaused, isFalse);
    expect(find.byType(BackButton), findsNothing);
  });

  testWidgets('pinching the preview zooms the camera', (tester) async {
    final live = FakeLiveScanner()..maxZoom = 4;
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));
    final centre = tester.getCenter(find.byType(PinchZoom));

    final first = await tester.startGesture(centre - const Offset(40, 0));
    final second = await tester.startGesture(
      centre + const Offset(40, 0),
      pointer: 2,
    );
    for (var step = 1; step <= 4; step++) {
      await first.moveBy(const Offset(-10, 0));
      await second.moveBy(const Offset(10, 0));
      await tester.pump();
    }

    // The fingers moved from 80 to 160 apart: twice the zoom.
    expect(live.zoomLevel, closeTo(2, 1e-9));
    expect(find.text('2.0x'), findsOneWidget);

    // Spreading further stops at the camera's maximum.
    for (var step = 1; step <= 8; step++) {
      await first.moveBy(const Offset(-10, 0));
      await second.moveBy(const Offset(10, 0));
      await tester.pump();
    }
    expect(live.zoomLevel, 4);
    expect(find.text('4.0x'), findsOneWidget);

    await first.up();
    await second.up();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('scan.zoomLabel')), findsNothing);
  });

  testWidgets('dragging one finger does not zoom', (tester) async {
    final live = FakeLiveScanner()..maxZoom = 4;
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

    await tester.dragFrom(
      tester.getCenter(find.byType(PinchZoom)),
      const Offset(0, 120),
    );
    await tester.pump();

    expect(live.zoomLevel, 1);
    expect(find.byKey(const Key('scan.zoomLabel')), findsNothing);
  });

  testWidgets('the live camera fills the whole screen', (tester) async {
    final live = FakeLiveScanner();
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

    final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
    expect(tester.getRect(find.byType(LiveCameraView)), Offset.zero & screen);
  });

  testWidgets('a camera without a zoom range shows no zoom', (tester) async {
    final live = FakeLiveScanner();
    await pumpApp(tester, dependencies: testDependencies(liveScanner: live));
    final centre = tester.getCenter(find.byType(PinchZoom));

    final first = await tester.startGesture(centre - const Offset(40, 0));
    final second = await tester.startGesture(
      centre + const Offset(40, 0),
      pointer: 2,
    );
    for (var step = 1; step <= 4; step++) {
      await first.moveBy(const Offset(-10, 0));
      await second.moveBy(const Offset(10, 0));
      await tester.pump();
    }

    expect(live.zoomLevel, 1);
    expect(find.byKey(const Key('scan.zoomLabel')), findsNothing);
    await first.up();
    await second.up();
  });
}
