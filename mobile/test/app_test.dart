import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/app.dart';
import 'package:jamscan/state/auth_controller.dart';

import 'support/test_app.dart';

class _StartupAuth extends AuthController {
  _StartupAuth() : super.mock();

  final attempts = <Completer<AuthError?>>[];

  @override
  Future<AuthError?> initialize() {
    final attempt = Completer<AuthError?>();
    attempts.add(attempt);
    return attempt.future;
  }
}

Future<void> _pumpStartup(WidgetTester tester, _StartupAuth auth) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    JamScanApp(dependencies: testDependencies(auth: auth)),
  );
}

void main() {
  testWidgets('application starts on the Scan tab', (tester) async {
    await pumpApp(tester);

    expect(find.text('Fit the album cover inside the frame'), findsOneWidget);
    expect(find.byKey(const Key('scan.history')), findsOneWidget);
    expect(find.byKey(const Key('taskbar.profile')), findsOneWidget);
    expect(find.byKey(const Key('capture.search')), findsOneWidget);
    expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('startup waits for session restoration before showing Scan', (
    tester,
  ) async {
    final auth = _StartupAuth();
    await _pumpStartup(tester, auth);

    expect(auth.attempts, hasLength(1));
    expect(find.byKey(const Key('startup.loading')), findsOneWidget);
    expect(find.byKey(const Key('capture.shutter')), findsNothing);
    // Do not settle an intentionally animated loading screen.
    await tester.pump(const Duration(seconds: 1));
    expect(auth.attempts, hasLength(1));
    expect(find.byKey(const Key('capture.shutter')), findsNothing);

    auth.attempts.single.complete(null);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('startup.loading')), findsNothing);
    expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('startup failure stays outside the shell and can be retried', (
    tester,
  ) async {
    final auth = _StartupAuth();
    await _pumpStartup(tester, auth);
    auth.attempts.single.complete(AuthError.storageFailure);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('startup.error')), findsOneWidget);
    expect(find.byKey(const Key('capture.shutter')), findsNothing);

    await tester.tap(find.byKey(const Key('startup.retry')));
    await tester.pump();
    expect(auth.attempts, hasLength(2));
    expect(find.byKey(const Key('startup.loading')), findsOneWidget);
    expect(find.byKey(const Key('capture.shutter')), findsNothing);

    auth.attempts.last.complete(null);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('startup.error')), findsNothing);
    expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
