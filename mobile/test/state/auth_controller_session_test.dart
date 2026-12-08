import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/local_session_service.dart';
import 'package:jamscan/services/password_hasher.dart';
import 'package:jamscan/services/session_token_store.dart';
import 'package:jamscan/state/auth_controller.dart';

class ControlledTokenStore implements SessionTokenStore {
  String? token;
  bool failWrite = false;
  bool failClear = false;
  Completer<void>? writeStarted;
  Completer<void>? releaseWrite;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async {
    final started = writeStarted;
    if (started != null && !started.isCompleted) started.complete();
    final release = releaseWrite;
    if (release != null) await release.future;
    if (failWrite) throw Exception('Simulated secure write failure');
    token = value;
  }

  @override
  Future<void> clear() async {
    if (failClear) throw Exception('Simulated secure clear failure');
    token = null;
  }
}

void main() {
  late AppDatabase db;
  late ControlledTokenStore tokens;
  late LocalSessionService sessions;
  late AuthController auth;
  Future<AuthError?>? pendingRegistration;

  AuthController createController() {
    return AuthController.persistent(
      LocalAuthService(
        users: db.userDao,
        passwords: const Argon2PasswordHasher(),
      ),
      sessions: sessions,
    );
  }

  Future<void> registerUser() async {
    expect(
      await auth.register(
        displayName: 'Collector',
        email: 'collector@example.com',
        password: 'Strong-password-123!',
      ),
      isNull,
    );
  }

  setUp(() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    tokens = ControlledTokenStore();
    sessions = LocalSessionService(db.sessionDao, tokens);
    auth = createController();
    pendingRegistration = null;
  });

  tearDown(() async {
    final release = tokens.releaseWrite;
    if (release != null && !release.isCompleted) release.complete();
    try {
      final pending = pendingRegistration;
      if (pending != null) await pending;
    } finally {
      auth.dispose();
      await db.close();
    }
  });

  test('a fresh controller restores the registered profile', () async {
    await registerUser();
    final id = auth.user!.id;
    expect(tokens.token, isNotNull);

    auth.dispose();
    auth = createController();
    expect(auth.user, isNull);

    expect(await auth.initialize(), isNull);
    expect(auth.user?.id, id);
    expect(auth.user?.email, 'collector@example.com');
  });

  test('logout prevents restoration but preserves the account', () async {
    await registerUser();
    final id = auth.user!.id;

    expect(await auth.signOut(), isNull);
    expect(tokens.token, isNull);
    expect(await db.select(db.localSessions).get(), isEmpty);
    expect(await db.userDao.findById(id), isNotNull);

    auth.dispose();
    auth = createController();

    expect(await auth.initialize(), isNull);
    expect(auth.user, isNull);

    expect(
      await auth.signIn(
        email: 'collector@example.com',
        password: 'Strong-password-123!',
      ),
      isNull,
    );
    expect(auth.user?.id, id);
    expect(tokens.token, isNotNull);
  });

  test('renaming preserves the token and restores the updated name', () async {
    await registerUser();
    final token = tokens.token;

    expect(await auth.updateDisplayName('Updated Collector'), isNull);
    expect(tokens.token, token);

    auth.dispose();
    auth = createController();
    expect(await auth.initialize(), isNull);
    expect(auth.user?.displayName, 'Updated Collector');
  });

  test(
    'secure write failure does not sign in and permits a later retry',
    () async {
      tokens.failWrite = true;

      final error = await auth.register(
        displayName: 'Collector',
        email: 'collector@example.com',
        password: 'Strong-password-123!',
      );

      expect(error, AuthError.storageFailure);
      expect(auth.user, isNull);
      expect(await db.select(db.localSessions).get(), isEmpty);
      // Registration created the account before session storage failed.
      expect(await db.userDao.findByEmail('collector@example.com'), isNotNull);

      tokens.failWrite = false;
      expect(
        await auth.signIn(
          email: 'collector@example.com',
          password: 'Strong-password-123!',
        ),
        isNull,
      );
      expect(auth.isSignedIn, isTrue);
    },
  );

  test(
    'cancellation during secure write removes the pending session',
    () async {
      tokens.writeStarted = Completer<void>();
      tokens.releaseWrite = Completer<void>();

      pendingRegistration = auth.register(
        displayName: 'Collector',
        email: 'collector@example.com',
        password: 'Strong-password-123!',
      );

      await tokens.writeStarted!.future;
      auth.cancelPendingOperation();
      tokens.releaseWrite!.complete();

      expect(await pendingRegistration!, AuthError.cancelled);
      expect(auth.user, isNull);
      expect(tokens.token, isNull);
      expect(await db.select(db.localSessions).get(), isEmpty);
      expect(await sessions.restore(), isNull);
    },
  );

  test(
    'logout cleanup failure is reported and the session stays revoked',
    () async {
      await registerUser();
      tokens.failClear = true;

      expect(await auth.signOut(), AuthError.storageFailure);
      expect(auth.user, isNull);
      expect(tokens.token, isNotNull);
      expect(await db.select(db.localSessions).get(), isEmpty);

      tokens.failClear = false;
      expect(await auth.signOut(), isNull);
      expect(tokens.token, isNull);

      auth.dispose();
      auth = createController();
      expect(await auth.initialize(), isNull);
      expect(auth.user, isNull);
    },
  );

  test(
    'account deletion removes its session and prevents restoration',
    () async {
      await registerUser();
      final id = auth.user!.id;

      expect(await auth.deleteAccount(), isNull);
      expect(auth.user, isNull);
      expect(await db.userDao.findById(id), isNull);
      expect(await db.select(db.localSessions).get(), isEmpty);
      expect(tokens.token, isNull);

      auth.dispose();
      auth = createController();
      expect(await auth.initialize(), isNull);
      expect(auth.user, isNull);
    },
  );
}
