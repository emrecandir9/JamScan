import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/services/local_session_service.dart';
import 'package:jamscan/services/session_token_store.dart';

class FakeSessionTokenStore implements SessionTokenStore {
  String? token;
  bool failRead = false;
  bool failWrite = false;
  bool failClear = false;

  @override
  Future<String?> read() async {
    if (failRead) throw Exception('Simulated read failure');
    return token;
  }

  @override
  Future<void> write(String value) async {
    if (failWrite) throw Exception('Simulated write failure');
    token = value;
  }

  @override
  Future<void> clear() async {
    if (failClear) throw Exception('Simulated clear failure');
    token = null;
  }
}

void main() {
  late AppDatabase db;
  late FakeSessionTokenStore tokens;
  late LocalSessionService sessions;
  late int firstUserId;
  late int secondUserId;

  setUp(() async {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    tokens = FakeSessionTokenStore();
    sessions = LocalSessionService(db.sessionDao, tokens);

    firstUserId = await db.userDao.createUser(
      displayName: 'First',
      email: 'first@example.invalid',
      passwordHash: 'test-only-first',
    );
    secondUserId = await db.userDao.createUser(
      displayName: 'Second',
      email: 'second@example.invalid',
      passwordHash: 'test-only-second',
    );
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'stores a random token securely and only its digest in SQLite',
    () async {
      await sessions.start(firstUserId);

      final token = tokens.token!;
      expect(base64Url.decode(token), hasLength(32));

      final hash = await Sha256().hash(utf8.encode(token));
      final expectedDigest = hash.bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();

      final row = await db.select(db.localSessions).getSingle();
      expect(row.userId, firstUserId);
      expect(row.tokenHash, expectedDigest);
      expect(row.tokenHash, isNot(token));
    },
  );

  test('a fresh service instance restores the stored profile', () async {
    await sessions.start(firstUserId);

    final freshService = LocalSessionService(db.sessionDao, tokens);
    final profile = await freshService.restore();

    expect(profile?.id, firstUserId);
    expect(profile?.displayName, 'First');
    expect(profile?.email, 'first@example.invalid');
  });

  test(
    'replacing a session generates a new token and switches profile',
    () async {
      await sessions.start(firstUserId);
      final firstToken = tokens.token;

      await sessions.start(secondUserId);

      expect(tokens.token, isNot(firstToken));
      expect((await sessions.restore())?.id, secondUserId);
      expect(await db.select(db.localSessions).get(), hasLength(1));
      expect(await db.select(db.users).get(), hasLength(2));
    },
  );

  test('logout removes the session while preserving profiles', () async {
    await sessions.start(firstUserId);
    await sessions.end();

    expect(tokens.token, isNull);
    expect(await db.select(db.localSessions).get(), isEmpty);
    expect(await sessions.restore(), isNull);
    expect(await db.select(db.users).get(), hasLength(2));
  });

  test('a missing secure token clears orphaned database sessions', () async {
    await sessions.start(firstUserId);
    tokens.token = null;

    expect(await sessions.restore(), isNull);
    expect(await db.select(db.localSessions).get(), isEmpty);
  });

  test('malformed and unmatched tokens cannot restore a session', () async {
    for (final invalid in [
      'not-a-token',
      base64UrlEncode(List<int>.filled(32, 0)),
    ]) {
      await sessions.start(firstUserId);
      tokens.token = invalid;

      expect(await sessions.restore(), isNull);
      expect(tokens.token, isNull);
      expect(await db.select(db.localSessions).get(), isEmpty);
    }
  });

  test('a deleted profile cannot be restored', () async {
    await sessions.start(firstUserId);
    await db.userDao.deleteUser(firstUserId);

    expect(await sessions.restore(), isNull);
    expect(tokens.token, isNull);
    expect(await db.userDao.findById(secondUserId), isNotNull);
  });

  test(
    'secure write failure leaves no active session and permits retry',
    () async {
      await sessions.start(firstUserId);
      tokens.failWrite = true;

      await expectLater(sessions.start(secondUserId), throwsException);

      expect(await db.select(db.localSessions).get(), isEmpty);
      expect(tokens.token, isNull);

      tokens.failWrite = false;
      await sessions.start(secondUserId);
      expect((await sessions.restore())?.id, secondUserId);
    },
  );

  test('database rejection removes the newly written token', () async {
    await expectLater(sessions.start(999999), throwsA(isA<SqliteException>()));

    expect(tokens.token, isNull);
    expect(await db.select(db.localSessions).get(), isEmpty);
  });

  test('failed token deletion cannot restore a revoked session', () async {
    await sessions.start(firstUserId);
    final originalToken = tokens.token;
    tokens.failClear = true;

    await expectLater(sessions.end(), throwsException);

    expect(tokens.token, originalToken);
    expect(await db.select(db.localSessions).get(), isEmpty);

    tokens.failClear = false;
    expect(await sessions.restore(), isNull);
    expect(tokens.token, isNull);
  });

  test('read failure propagates and a later restore can succeed', () async {
    await sessions.start(firstUserId);
    tokens.failRead = true;

    await expectLater(sessions.restore(), throwsException);

    tokens.failRead = false;
    expect((await sessions.restore())?.id, firstUserId);
  });

  test('queued logout runs after session creation', () async {
    final starting = sessions.start(firstUserId);
    final ending = sessions.end();

    await Future.wait([starting, ending]);

    expect(tokens.token, isNull);
    expect(await db.select(db.localSessions).get(), isEmpty);
    expect(await sessions.restore(), isNull);
  });
}
