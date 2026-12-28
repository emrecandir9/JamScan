import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  test('creates a profile and finds it by ID and normalized email', () async {
    final id = await db.userDao.createUser(
      displayName: '  Gloria  ',
      email: '  Gloria@Example.com  ',
      passwordHash: 'test-only-encoded-hash',
    );

    final byId = await db.userDao.findById(id);
    final byEmail = await db.userDao.findByEmail(' GLORIA@example.com ');

    expect(byId, isNotNull);
    expect(byId!.displayName, 'Gloria');
    expect(byId.email, 'gloria@example.com');
    expect(byId.passwordHash, 'test-only-encoded-hash');
    expect(byEmail?.id, id);
  });

  test('unknown profiles return null', () async {
    expect(await db.userDao.findById(999), isNull);
    expect(await db.userDao.findByEmail('missing@example.com'), isNull);
  });

  test(
    'rejects duplicate normalized emails without replacing the user',
    () async {
      final id = await db.userDao.createUser(
        displayName: 'Original',
        email: 'gloria@example.com',
        passwordHash: 'original-test-hash',
      );

      await expectLater(
        db.userDao.createUser(
          displayName: 'Duplicate',
          email: ' GLORIA@EXAMPLE.COM ',
          passwordHash: 'different-test-hash',
        ),
        throwsA(
          isA<SqliteException>().having(
            (error) => error.extendedResultCode,
            'SQLite unique constraint code',
            2067,
          ),
        ),
      );

      final users = await db.select(db.users).get();
      expect(users, hasLength(1));
      expect(users.single.id, id);
      expect(users.single.displayName, 'Original');
      expect(users.single.passwordHash, 'original-test-hash');
    },
  );

  test('updates only the selected profile display name', () async {
    final firstId = await db.userDao.createUser(
      displayName: 'First',
      email: 'first@example.com',
      passwordHash: 'first-test-hash',
    );
    final secondId = await db.userDao.createUser(
      displayName: 'Second',
      email: 'second@example.com',
      passwordHash: 'second-test-hash',
    );

    final changed = await db.userDao.updateDisplayName(
      userId: firstId,
      displayName: '  Updated  ',
    );

    expect(changed, 1);

    final first = await db.userDao.findById(firstId);
    final second = await db.userDao.findById(secondId);

    expect(first?.displayName, 'Updated');
    expect(first?.email, 'first@example.com');
    expect(first?.passwordHash, 'first-test-hash');
    expect(second?.displayName, 'Second');
  });

  test('updating a missing profile changes no rows', () async {
    final changed = await db.userDao.updateDisplayName(
      userId: 999,
      displayName: 'Nobody',
    );

    expect(changed, 0);
    expect(await db.select(db.users).get(), isEmpty);
  });
}
