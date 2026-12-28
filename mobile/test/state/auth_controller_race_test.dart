import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/password_hasher.dart';
import 'package:jamscan/state/auth_controller.dart';

/// Pauses hashing so tests can trigger logout or cancellation while waiting.
class PausedPasswordHasher implements PasswordHasher {
  final started = Completer<void>();
  final release = Completer<void>();
  final PasswordHasher _delegate = const Argon2PasswordHasher();

  @override
  Future<String> hash(String password) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    return _delegate.hash(password);
  }

  @override
  Future<bool> verify(String password, String encodedHash) {
    return _delegate.verify(password, encodedHash);
  }
}

void main() {
  late AppDatabase db;
  late AuthController auth;
  late PausedPasswordHasher passwords;
  Future<AuthError?>? registration;

  setUp(() {
    registration = null;
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    passwords = PausedPasswordHasher();
    auth = AuthController.persistent(
      LocalAuthService(users: db.userDao, passwords: passwords),
    );
  });

  tearDown(() async {
    // Finish pending work before closing its database, even if a test fails.
    if (!passwords.release.isCompleted) {
      passwords.release.complete();
    }
    try {
      final pending = registration;
      if (pending != null) await pending;
    } finally {
      auth.dispose();
      await db.close();
    }
  });

  Future<void> startRegistration() async {
    registration = auth.register(
      displayName: 'Collector',
      email: 'collector@example.com',
      password: 'Strong-password-123!',
    );
    await passwords.started.future;
  }

  test('rejects a second operation while registration is running', () async {
    await startRegistration();

    final secondResult = await auth.signIn(
      email: 'collector@example.com',
      password: 'Strong-password-123!',
    );

    expect(secondResult, AuthError.busy);
    expect(auth.user, isNull);

    passwords.release.complete();
    expect(await registration!, isNull);
    expect(auth.isSignedIn, isTrue);
    expect(await db.select(db.users).get(), hasLength(1));
  });

  test('cancellation prevents a late registration from signing in', () async {
    await startRegistration();

    auth.cancelPendingOperation();
    passwords.release.complete();

    expect(await registration!, AuthError.cancelled);
    expect(auth.user, isNull);
    expect(auth.isSignedIn, isFalse);

    // Cancellation stops the session change, not the database operation.
    // The created account remains available for an explicit later login.
    expect(await db.userDao.findByEmail('collector@example.com'), isNotNull);

    final loginResult = await auth.signIn(
      email: 'collector@example.com',
      password: 'Strong-password-123!',
    );
    expect(loginResult, isNull);
    expect(auth.isSignedIn, isTrue);
  });

  test('logout prevents a pending registration from signing back in', () async {
    await startRegistration();

    final signingOut = auth.signOut();
    passwords.release.complete();

    expect(await registration!, AuthError.cancelled);
    expect(await signingOut, isNull);
    expect(auth.user, isNull);
    expect(auth.isSignedIn, isFalse);
  });
}
