// S3-02: profile and navigation. Signing in, out and switching accounts
// must show the right user's data and never leak one user's state into
// the next (or into the guest view).
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/state/auth_controller.dart';

import '../support/test_app.dart';

Future<void> signInFromLoginScreen(
  WidgetTester tester, {
  String email = AuthController.demoEmail,
  String password = AuthController.demoPassword,
}) async {
  await tester.enterText(find.byKey(const Key('login.email')), email);
  await tester.enterText(find.byKey(const Key('login.password')), password);
  await tapKey(tester, 'login.submit');
}

/// Signs out, then registers and signs in as a new user, as the app would
/// after Log out → Create account.
Future<void> switchToNewAccount(
  WidgetTester tester,
  AppDependencies deps, {
  String name = 'Sam',
  String email = 'sam@example.com',
}) async {
  await deps.auth.signOut();
  await tester.pumpAndSettle();
  final error = await deps.auth.register(
    displayName: name,
    email: email,
    password: 'longenough',
  );
  expect(error, isNull);
  await tester.pumpAndSettle();
}

Finder stat(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(Column));

void main() {
  group('signing in', () {
    testWidgets('signing in from the history prompt opens the history', (
      tester,
    ) async {
      final deps = await pumpApp(tester);

      await tapKey(tester, 'scan.history');
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      await signInFromLoginScreen(tester);

      expect(deps.auth.isSignedIn, isTrue);
      // The history the guest asked for opens without a second tap.
      expect(find.text('Clear all'), findsOneWidget);
    });

    testWidgets('dismissing the history prompt keeps the guest on Scan', (
      tester,
    ) async {
      final deps = await pumpApp(tester);

      await tapKey(tester, 'scan.history');
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue as guest'));
      await tester.pumpAndSettle();

      expect(deps.auth.isSignedIn, isFalse);
      expect(find.text('Clear all'), findsNothing);
      expect(find.byKey(const Key('scan.history')), findsOneWidget);
    });

    testWidgets('creating an account confirms it was created', (tester) async {
      await pumpApp(tester);
      await tapKey(tester, 'taskbar.profile');
      await tester.tap(find.text('Create account'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('login.name')), 'Sam');
      await tester.enterText(
        find.byKey(const Key('login.email')),
        'sam@example.com',
      );
      await tester.enterText(
        find.byKey(const Key('login.password')),
        'longenough',
      );
      await tapKey(tester, 'login.submit');

      expect(find.text('Account created. Welcome, Sam'), findsOneWidget);
      expect(find.text('Sam'), findsOneWidget);
      expect(find.text('sam@example.com'), findsOneWidget);
    });

    testWidgets('signing in shows the profile of that user', (tester) async {
      await pumpApp(tester);
      await tapKey(tester, 'taskbar.profile');
      expect(find.text("You're browsing as a guest"), findsOneWidget);

      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      await signInFromLoginScreen(tester);

      expect(find.text('Signed in as Demo Collector'), findsOneWidget);
      expect(find.text('Demo Collector'), findsOneWidget);
      expect(find.text(AuthController.demoEmail), findsOneWidget);
      expect(find.byTooltip('Settings'), findsOneWidget);
    });
  });

  group('switching accounts', () {
    testWidgets('the profile shows the new user and their own counts', (
      tester,
    ) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await tapKey(tester, 'taskbar.profile');
      expect(find.text('Demo Collector'), findsOneWidget);
      expect(deps.library.ownedCount, greaterThan(0));

      await switchToNewAccount(tester, deps);

      expect(find.text('Demo Collector'), findsNothing);
      expect(find.text('Sam'), findsOneWidget);
      for (final label in ['Owned', 'Wishlist', 'Scans']) {
        expect(
          find.descendant(of: stat(label).first, matching: find.text('0')),
          findsOneWidget,
          reason: '$label should start at 0 for a new account',
        );
      }
    });

    testWidgets("the next user never sees the previous user's lists", (
      tester,
    ) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await tapKey(tester, 'taskbar.library');
      expect(find.text('My Vinyl'), findsOneWidget);

      await switchToNewAccount(tester, deps);

      expect(find.text('My Vinyl'), findsNothing);
      expect(find.text('Your library is empty'), findsOneWidget);
      expect(deps.history.items, isEmpty);
    });

    testWidgets('signing back in restores that account\'s data', (
      tester,
    ) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      final demoLists = deps.library.lists.length;

      await switchToNewAccount(tester, deps);
      expect(deps.library.lists.single, deps.library.wishlist);
      expect(deps.library.wishlist!.entries, isEmpty);

      await deps.auth.signOut();
      await deps.auth.signIn(
        email: AuthController.demoEmail,
        password: AuthController.demoPassword,
      );
      await tester.pumpAndSettle();

      expect(deps.library.lists.length, demoLists);
    });

    testWidgets('a library search is cleared when the account changes', (
      tester,
    ) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await tapKey(tester, 'taskbar.library');
      await tester.tap(find.byTooltip('Search library'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('library.filter')), 'zzz');
      await tester.pumpAndSettle();

      await switchToNewAccount(tester, deps);

      expect(find.byKey(const Key('library.filter')), findsNothing);
      expect(find.byTooltip('Search library'), findsOneWidget);
      expect(find.text('Your library is empty'), findsOneWidget);
    });

    testWidgets('logging out shows the guest views everywhere', (tester) async {
      await pumpApp(tester, dependencies: testDependencies(signedIn: true));
      await tapKey(tester, 'taskbar.profile');

      await tester.tap(find.text('Log out'));
      await tester.pumpAndSettle();

      expect(find.text('Signed out'), findsOneWidget);
      expect(find.text("You're browsing as a guest"), findsOneWidget);
      expect(find.byTooltip('Settings'), findsNothing);

      await tapKey(tester, 'taskbar.library');
      expect(find.text('Sign in to build your library'), findsOneWidget);
      expect(find.text('My Vinyl'), findsNothing);

      await tapKey(tester, 'taskbar.scan');
      await tapKey(tester, 'scan.history');
      expect(find.text('Sign in to keep your history'), findsOneWidget);
    });
  });

  group('deleting the demo account', () {
    testWidgets('its credentials are no longer offered', (tester) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await tapKey(tester, 'taskbar.profile');
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete account'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Delete account'));
      await tester.pumpAndSettle();
      expect(deps.auth.isSignedIn, isFalse);
      expect(deps.auth.hasDemoAccount, isFalse);

      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();

      expect(find.textContaining(AuthController.demoPassword), findsNothing);
      expect(
        find.text('Accounts are saved on this phone only.'),
        findsOneWidget,
      );
    });

    testWidgets('a new account with the demo email starts empty', (
      tester,
    ) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      final id = deps.auth.user!.id;
      await deps.auth.deleteAccount();
      deps.library.forgetDeletedProfile(id);
      deps.history.forgetDeletedProfile(id);
      await tester.pumpAndSettle();

      final error = await deps.auth.register(
        displayName: 'New owner',
        email: AuthController.demoEmail,
        password: 'longenough',
      );
      await tester.pumpAndSettle();

      expect(error, isNull);
      expect(deps.auth.user!.isDemo, isFalse);
      expect(deps.library.lists.single, deps.library.wishlist);
      expect(deps.library.wishlist!.entries, isEmpty);
      expect(deps.history.items, isEmpty);
    });
  });
}
