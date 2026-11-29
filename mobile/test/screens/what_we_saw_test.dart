import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/routing/app_routes.dart';
import 'package:jamscan/screens/video_import/what_we_saw_screen.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/video_import_session.dart';
import 'package:jamscan/vision/geometry.dart';

import '../support/fake_video_frames.dart';
import '../support/test_app.dart';

Future<VideoImportSession> _finishedSession(
  WidgetTester tester, {
  bool blurrySecond = false,
}) async {
  final frames = FakeVideoFrames(length: const Duration(seconds: 2));
  final session = VideoImportSession(
    frames: frames,
    api: ScriptedScanApi(
      byWindow: {
        0: [geometryCover('rumours', side: 0.4)],
      },
    ),
    details: const BasicReleaseDetails(),
    sampler: blurrySecond
        ? blurrySampler(frames, from: 1000, to: 1500)
        : fakeSampler(frames),
    cropper: (_, _) async => null,
  );
  await tester.runAsync(() => session.start('v'));
  addTearDown(session.dispose);
  return session;
}

/// Opens the screen from a button and returns what it popped with.
Future<String? Function()> _open(
  WidgetTester tester,
  VideoImportSession session,
) async {
  String? popped;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            popped = await Navigator.of(context).push<String>(
              MaterialPageRoute(
                builder: (_) => WhatWeSawScreen(session: session),
              ),
            );
          },
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return () => popped;
}

void main() {
  test('cropAround uses the largest cover and stays in frame', () {
    final rect = cropAround(const Point2(0.95, 0.5), [
      geometryCover('a', side: 0.2),
      geometryCover('b', side: 0.4),
    ], 1);
    expect(rect.left, closeTo(0.6, 1e-9));
    expect(rect.top, closeTo(0.3, 1e-9));
    expect(rect.right, closeTo(1.0, 1e-9));
    expect(rect.bottom, closeTo(0.7, 1e-9));
  });

  test('cropAround falls back to 0.35 of the short side', () {
    // Landscape 16:9: the short side is the height, so the square is 0.35
    // of the height and 0.35 * 9 / 16 of the width.
    final rect = cropAround(const Point2(0.5, 0.5), const [], 16 / 9);
    expect(rect.height, closeTo(0.35, 1e-9));
    expect(rect.width, closeTo(0.35 * 9 / 16, 1e-9));
    expect(rect.center.dx, closeTo(0.5, 1e-9));
  });

  testWidgets('strip shows every window, blurry ones greyed with time', (
    tester,
  ) async {
    final session = await _finishedSession(tester, blurrySecond: true);
    await _open(tester, session);

    expect(find.byKey(const Key('whatWeSaw.thumb')), findsNWidgets(3));
    expect(find.byKey(const Key('whatWeSaw.blurry')), findsOneWidget);
    expect(find.text('0:01'), findsOneWidget);
  });

  testWidgets('tapping inside an outline returns its release id', (
    tester,
  ) async {
    final session = await _finishedSession(tester);
    final popped = await _open(tester, session);

    // The cover spans 0.1 to 0.5 of the first frame.
    final frame = tester.getRect(find.byKey(const Key('whatWeSaw.frame')));
    await tester.tapAt(
      frame.topLeft + Offset(frame.width * 0.3, frame.height * 0.3),
    );
    await tester.pumpAndSettle();

    expect(popped(), 'rumours');
  });

  testWidgets('tapping outside an outline cuts out that part of the frame', (
    tester,
  ) async {
    final session = await _finishedSession(tester);
    await _open(tester, session);

    // The fake frame is not a real JPEG, so the cut-out comes back empty;
    // what matters is that the work reaches the isolate and finishes.
    final frame = tester.getRect(find.byKey(const Key('whatWeSaw.frame')));
    await tester.runAsync(() async {
      await tester.tapAt(
        frame.topLeft + Offset(frame.width * 0.8, frame.height * 0.8),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
    });
    await tester.pump();

    expect(find.text('Could not cut out that part of the frame.'), findsOne);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('manual search shows the reference image', (tester) async {
    await pumpApp(tester);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.pushNamed(
      AppRoutes.manualSearch,
      arguments: const ManualSearchArgs(
        referenceImagePath: '/nonexistent/crop.jpg',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('search.reference')), findsOneWidget);
  });
}
