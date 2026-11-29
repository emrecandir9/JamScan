import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/routing/app_routes.dart';
import 'package:jamscan/screens/video_import/what_we_saw_screen.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/video_import_session.dart';
import 'package:jamscan/vision/geometry.dart';

import '../support/fake_video_frames.dart';
import '../vision/scene.dart';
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
  test('regionAt picks the cover outline under the tap', () {
    const w = 320.0, h = 240.0;
    final left = square(20, 60, 110);
    final right = square(180, 50, 120);
    final frame = renderScene(
      width: w.toInt(),
      height: h.toInt(),
      covers: [
        PlacedCover(left, darkArtwork),
        PlacedCover(right, darkArtwork),
      ],
      clutter: false,
    );

    final region = regionAt(frame, const Point2(240 / w, 110 / h));

    final truth = Quad(right).corners;
    for (var i = 0; i < 4; i++) {
      expect(region[i].x * w, closeTo(truth[i].x, 5));
      expect(region[i].y * h, closeTo(truth[i].y, 5));
    }
  });

  test('regionAt without an outline uses a short-side square at the tap', () {
    final frame = renderScene(
      width: 320,
      height: 240,
      covers: const [],
      clutter: false,
    );

    // Near the right edge: the square (0.75 of the width, all the height)
    // is moved to stay in the frame.
    final region = regionAt(frame, const Point2(0.95, 0.5));

    expect(region[0].x, closeTo(0.25, 1e-9));
    expect(region[0].y, closeTo(0, 1e-9));
    expect(region[2].x, closeTo(1, 1e-9));
    expect(region[2].y, closeTo(1, 1e-9));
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
