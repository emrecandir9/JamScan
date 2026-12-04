import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';

void main() {
  late AppDatabase db;
  late int firstUserId;
  late int secondUserId;

  final firstHash = List.filled(64, 'a').join();
  final secondHash = List.filled(64, 'b').join();

  setUp(() async {
    db = AppDatabase.withExecutor(NativeDatabase.memory());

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

  test('creates a session and resolves its profile', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );

    final user = await db.sessionDao.findUserForTokenHash(firstHash);

    expect(user?.id, firstUserId);
    expect(await db.select(db.localSessions).get(), hasLength(1));
    expect(await db.sessionDao.findUserForTokenHash(secondHash), isNull);
  });

  test('replacing a session invalidates the old token', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );
    await db.sessionDao.replaceSession(
      userId: secondUserId,
      tokenHash: secondHash,
    );

    expect(await db.sessionDao.findUserForTokenHash(firstHash), isNull);
    final user = await db.sessionDao.findUserForTokenHash(secondHash);
    expect(user?.id, secondUserId);
    expect(await db.select(db.localSessions).get(), hasLength(1));
    expect(await db.select(db.users).get(), hasLength(2));
  });

  test('revoking an old token leaves the replacement session intact', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );
    await db.sessionDao.replaceSession(
      userId: secondUserId,
      tokenHash: secondHash,
    );

    expect(await db.sessionDao.revokeTokenHash(firstHash), 0);
    expect(
      (await db.sessionDao.findUserForTokenHash(secondHash))?.id,
      secondUserId,
    );

    expect(await db.sessionDao.revokeTokenHash(secondHash), 1);
    expect(await db.sessionDao.findUserForTokenHash(secondHash), isNull);
    expect(await db.select(db.users).get(), hasLength(2));
  });

  test('revoking all sessions preserves profiles', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );

    expect(await db.sessionDao.revokeAll(), 1);
    expect(await db.select(db.localSessions).get(), isEmpty);
    expect(await db.select(db.users).get(), hasLength(2));
  });

  test(
    'failed replacement rolls back deletion of the previous session',
    () async {
      await db.sessionDao.replaceSession(
        userId: firstUserId,
        tokenHash: firstHash,
      );

      await expectLater(
        db.sessionDao.replaceSession(userId: 999999, tokenHash: secondHash),
        throwsA(
          isA<SqliteException>().having(
            (error) => error.extendedResultCode,
            'foreign-key constraint code',
            787,
          ),
        ),
      );

      expect(
        (await db.sessionDao.findUserForTokenHash(firstHash))?.id,
        firstUserId,
      );
      expect(await db.sessionDao.findUserForTokenHash(secondHash), isNull);
      expect(await db.select(db.localSessions).get(), hasLength(1));
    },
  );

  test('deleting a profile cascades to its session', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );

    await db.userDao.deleteUser(firstUserId);

    expect(await db.select(db.localSessions).get(), isEmpty);
    expect(await db.sessionDao.findUserForTokenHash(firstHash), isNull);
    expect(await db.userDao.findById(secondUserId), isNotNull);
  });

  test('invalid digest is rejected without replacing the session', () async {
    await db.sessionDao.replaceSession(
      userId: firstUserId,
      tokenHash: firstHash,
    );

    for (final invalid in ['', 'raw-token', List.filled(64, 'Z').join()]) {
      await expectLater(
        () => db.sessionDao.replaceSession(
          userId: secondUserId,
          tokenHash: invalid,
        ),
        throwsArgumentError,
      );
    }

    expect(
      (await db.sessionDao.findUserForTokenHash(firstHash))?.id,
      firstUserId,
    );
  });
}
