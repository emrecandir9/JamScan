import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/state/recognition_session.dart';
import 'package:jamscan/vision/frame_scanner.dart';
import 'package:jamscan/widgets/viewfinder.dart';

import '../support/fake_live_scanner.dart';
import '../support/fake_recognition_api.dart';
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

    live.serviceUnavailable = true;
    await tester.pump();
    expect(inPanel('Service unavailable'), findsOneWidget);

    live.serviceUnavailable = false;
    await tester.pump();
    expect(find.byKey(const Key('scan.liveResults')), findsNothing);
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
