import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/state/preview_player.dart';
import 'package:jamscan/state/recognition_session.dart';
import 'package:jamscan/vision/frame_scanner.dart';
import 'package:jamscan/widgets/viewfinder.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/widgets/live_recognition_error_banner.dart';

import '../support/fake_live_scanner.dart';
import '../support/fake_preview_audio.dart';
import '../support/fake_recognition_api.dart';
import '../support/fake_release_api.dart';
import '../support/test_app.dart';

LiveMatch found(String releaseId) => LiveMatch(
  candidate(releaseId),
  img.encodeJpg(img.Image(width: 16, height: 16)),
);

Finder inPanel(String text) => find.descendant(
  of: find.byKey(const Key('scan.liveResults')),
  matching: find.text(text),
);

void main() {
  late FakeLiveScanner live;

  Future<void> pumpLive(WidgetTester tester) async {
    live = FakeLiveScanner();
    await pumpApp(
      tester,
      dependencies: testDependencies(
        liveScanner: live,
        session: RecognitionSession(api: FakeRecognitionApi()),
      ),
    );
    // Live results only come in live mode; photo mode is the default.
    await tapKey(tester, 'scan.mode.live');
  }

  testWidgets('an album found in the camera is listed and opens', (
    tester,
  ) async {
    await pumpLive(tester);

    live.matchController.add(found(MockCatalog.rumours.id));
    await tester.pumpAndSettle();
    expect(inPanel('Rumours'), findsOneWidget);
    expect(inPanel('Done'), findsOneWidget);

    await tester.tap(inPanel('Rumours'));
    await tester.pumpAndSettle();
    expect(find.text('Tracklist'), findsOneWidget);
    expect(find.textContaining('Fleetwood Mac'), findsWidgets);

    // Back on the camera, the result is still there (FR-10).
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(inPanel('Rumours'), findsOneWidget);
  });

  testWidgets('only opening a live result autoplays its top preview', (
    tester,
  ) async {
    final api = FakeReleaseApi();
    api.releases[kindOfBlueId]!['tracks'] = [
      {
        'title': 'First',
        'preview_url': 'https://example.test/first.m4a',
        'popularity_rank': 2,
      },
      {
        'title': 'Popular',
        'preview_url': 'https://example.test/top.m4a',
        'popularity_rank': 1,
      },
    ];
    final audio = FakePreviewAudio();
    live = FakeLiveScanner();
    final deps = testDependencies(
      liveScanner: live,
      session: RecognitionSession(
        api: FakeRecognitionApi(),
        details: realServices(api).details,
      ),
      player: PreviewPlayer(audioFactory: () => audio),
    );
    deps.settings.autoplayTopTrack = true;
    await pumpApp(tester, dependencies: deps);
    await tapKey(tester, 'scan.mode.live');
    live.matchController.add(found(kindOfBlueId));
    await tester.pumpAndSettle();
    expect(audio.playCalls, 0);
    await tester.tap(inPanel('Kind Of Blue'));
    await tester.pumpAndSettle();
    expect(find.text('Tracklist'), findsOneWidget);
    expect(audio.url, endsWith('/top.m4a'));
    expect(audio.playCalls, 1);
  });

  testWidgets('the results strip stays above the guide square', (tester) async {
    await pumpLive(tester);
    final frameBefore = tester.getRect(find.byType(ViewfinderFrame));
    for (final album in [
      MockCatalog.rumours,
      MockCatalog.kindOfBlue,
      MockCatalog.discovery,
    ]) {
      live.matchController.add(found(album.id));
    }
    await tester.pumpAndSettle();

    final strip = tester.getRect(find.byKey(const Key('scan.liveResults')));
    final frame = tester.getRect(find.byType(ViewfinderFrame));
    expect(strip.bottom, lessThanOrEqualTo(frame.top));
    // The guide square does not move when results arrive.
    expect(frame, frameBefore);
  });

  testWidgets('an unreachable service is shown until it answers again', (
    tester,
  ) async {
    await pumpLive(tester);

    expect(find.byType(LiveRecognitionErrorBanner), findsNothing);

    // Simulate an unavailable recognition service.
    live.serviceUnavailable = true;

    await tester.pump();

    expect(find.byType(LiveRecognitionErrorBanner), findsOneWidget);

    expect(find.text('Recognition service unavailable'), findsOneWidget);

    // The old generic status chip is no longer needed.
    expect(inPanel('Service unavailable'), findsNothing);

    // The camera viewfinder remains available.
    expect(find.byType(ViewfinderFrame), findsOneWidget);

    expect(tester.takeException(), isNull);

    // Simulate a successful recognition response.
    live.serviceUnavailable = false;

    await tester.pump();

    expect(find.byType(LiveRecognitionErrorBanner), findsNothing);

    expect(find.byKey(const Key('scan.liveResults')), findsNothing);

    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'S3-08 live connection error displays typed feedback and recovers',
    (tester) async {
      await pumpLive(tester);

      live.recognitionError = const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Connection refused',
      );

      live.serviceUnavailable = true;

      await tester.pump();

      expect(find.text('Connection unavailable'), findsOneWidget);

      expect(find.byType(LiveRecognitionErrorBanner), findsOneWidget);

      expect(find.byType(ViewfinderFrame), findsOneWidget);

      expect(tester.takeException(), isNull);

      live.recognitionError = null;
      live.serviceUnavailable = false;

      await tester.pump();

      expect(find.byType(LiveRecognitionErrorBanner), findsNothing);

      expect(find.text('Connection unavailable'), findsNothing);

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('S3-08 recognised albums remain available during an outage', (
    tester,
  ) async {
    await pumpLive(tester);

    live.matchController.add(found(MockCatalog.rumours.id));

    await tester.pumpAndSettle();

    expect(inPanel('Rumours'), findsOneWidget);

    live.recognitionError = const RecognitionException(
      kind: RecognitionErrorKind.connection,
      message: 'Connection refused',
    );

    live.serviceUnavailable = true;

    await tester.pump();

    expect(find.byType(LiveRecognitionErrorBanner), findsOneWidget);

    expect(inPanel('Rumours'), findsOneWidget);

    expect(inPanel('Done'), findsOneWidget);

    expect(tester.takeException(), isNull);

    live.recognitionError = null;
    live.serviceUnavailable = false;

    await tester.pump();

    expect(find.byType(LiveRecognitionErrorBanner), findsNothing);

    expect(inPanel('Rumours'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets('results can be dismissed', (tester) async {
    await pumpLive(tester);
    live.matchController.add(found(MockCatalog.rumours.id));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('scan.liveResults')),
        matching: find.byTooltip('Dismiss'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('scan.liveResults')), findsNothing);
  });
}
