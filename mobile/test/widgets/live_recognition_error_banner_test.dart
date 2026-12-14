import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/widgets/live_recognition_error_banner.dart';

Future<void> showBanner(WidgetTester tester, RecognitionException error) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            LiveRecognitionErrorBanner(error: error),
            const Expanded(child: SizedBox()),
            const Text('Camera controls'),
          ],
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('connection failure displays typed feedback', (tester) async {
    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Connection refused',
      ),
    );

    expect(find.text('Connection unavailable'), findsOneWidget);

    expect(find.byIcon(Icons.wifi_off_rounded), findsOneWidget);

    expect(find.text('Camera controls'), findsOneWidget);
  });

  testWidgets('timeout displays timeout-specific feedback', (tester) async {
    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.timeout,
        message: 'Timeout',
      ),
    );

    expect(find.text('Recognition timed out'), findsOneWidget);

    expect(find.byIcon(Icons.timer_outlined), findsOneWidget);
  });

  testWidgets('rate limit explains that recognition is waiting', (
    tester,
  ) async {
    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.rateLimited,
        message: 'Too many requests',
        retryAfter: Duration(seconds: 10),
      ),
    );

    expect(find.text('Too many requests'), findsOneWidget);

    expect(find.text('Waiting before sending another frame.'), findsOneWidget);
  });

  testWidgets('invalid image explains fresh-frame recovery', (tester) async {
    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.invalidImage,
        message: 'Invalid frame',
      ),
    );

    expect(find.text('Invalid image'), findsOneWidget);

    expect(find.text('Trying another camera frame.'), findsOneWidget);
  });

  testWidgets('internal diagnostic messages are not displayed', (tester) async {
    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.serverError,
        message: 'Internal runtime exception with stack trace',
      ),
    );

    expect(
      find.text('Internal runtime exception with stack trace'),
      findsNothing,
    );

    expect(find.text('Server error'), findsOneWidget);
  });

  testWidgets('banner remains compact on a narrow phone screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;

    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await showBanner(
      tester,
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    expect(
      find.byKey(const Key('liveRecognition.errorBanner')),
      findsOneWidget,
    );

    expect(tester.takeException(), isNull);
  });
}
