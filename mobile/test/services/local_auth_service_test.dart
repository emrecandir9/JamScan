import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/models/auth_error.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/password_hasher.dart';

Matcher failsWith(AuthError error) {
  return throwsA(
    isA<AuthFailure>().having((failure) => failure.error, 'error', error),
  );
}

void main() {
  const passwords = Argon2PasswordHasher();
  late AppDatabase db;
  late LocalAuthService auth;

  setUp(() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    auth = LocalAuthService(users: db.userDao, passwords: passwords);
  });

  tearDown(() async {
    await db.close();
  });

  test('registers a normalized profile and stores a password hash', () async {
    final profile = await auth.register(
      displayName: '  Gloria  ',
      email: ' GLORIA@Example.com ',
      password: 'Strong-password-123!',
    );

    expect(profile.id, greaterThan(0));
    expect(profile.displayName, 'Gloria');
    expect(profile.email, 'gloria@example.com');

    final stored = await db.userDao.findById(profile.id);
    expect(stored, isNotNull);
    expect(stored!.passwordHash, isNot('Strong-password-123!'));
    expect(
      await passwords.verify('Strong-password-123!', stored.passwordHash),
      isTrue,
    );
  });

  test('signs in using a normalized email', () async {
    final registered = await auth.register(
      displayName: 'Gloria',
      email: 'gloria@example.com',
      password: 'Strong-password-123!',
    );

    final signedIn = await auth.signIn(
      email: ' GLORIA@EXAMPLE.COM ',
      password: 'Strong-password-123!',
    );

    expect(signedIn, registered);
  });

  test('rejects wrong passwords and unknown accounts', () async {
    await auth.register(
      displayName: 'Gloria',
      email: 'gloria@example.com',
      password: 'Strong-password-123!',
    );

    await expectLater(
      auth.signIn(email: 'gloria@example.com', password: 'Wrong-password-123!'),
      failsWith(AuthError.invalidCredentials),
    );

    await expectLater(
      auth.signIn(
        email: 'missing@example.com',
        password: 'Strong-password-123!',
      ),
      failsWith(AuthError.invalidCredentials),
    );
  });

  test(
    'rejects duplicate email without replacing the original profile',
    () async {
      final original = await auth.register(
        displayName: 'Original',
        email: 'gloria@example.com',
        password: 'Original-password-123!',
      );

      await expectLater(
        auth.register(
          displayName: 'Replacement',
          email: ' GLORIA@EXAMPLE.COM ',
          password: 'Replacement-password-123!',
        ),
        failsWith(AuthError.emailTaken),
      );

      expect(await db.select(db.users).get(), hasLength(1));

      final signedIn = await auth.signIn(
        email: 'gloria@example.com',
        password: 'Original-password-123!',
      );
      expect(signedIn, original);
    },
  );

  test('rejects invalid registration without inserting profiles', () async {
    final cases = [
      (
        name: ' ',
        email: 'valid@example.com',
        password: 'Strong-password-123!',
        error: AuthError.missingName,
      ),
      (
        name: List.filled(101, 'a').join(),
        email: 'valid@example.com',
        password: 'Strong-password-123!',
        error: AuthError.nameTooLong,
      ),
      (
        name: 'Gloria',
        email: 'not-an-email',
        password: 'Strong-password-123!',
        error: AuthError.invalidEmail,
      ),
      (
        name: 'Gloria',
        email: 'valid@example.com',
        password: 'short',
        error: AuthError.weakPassword,
      ),
    ];

    for (final item in cases) {
      await expectLater(
        auth.register(
          displayName: item.name,
          email: item.email,
          password: item.password,
        ),
        failsWith(item.error),
      );
    }

    expect(await db.select(db.users).get(), isEmpty);
  });

  test('rejects a malformed stored password hash', () async {
    await db.userDao.createUser(
      displayName: 'Legacy fixture',
      email: 'legacy@example.com',
      passwordHash: 'not-a-real-hash',
    );

    await expectLater(
      auth.signIn(
        email: 'legacy@example.com',
        password: 'Strong-password-123!',
      ),
      failsWith(AuthError.invalidCredentials),
    );
  });

  test('registration survives closing and reopening the database', () async {
    // Close the default in-memory database before opening the file database.
    await db.close();

    final directory = await Directory.systemTemp.createTemp('jamscan-auth-');
    try {
      final file = File(
        '${directory.path}${Platform.pathSeparator}profiles.sqlite',
      );

      final firstDb = AppDatabase.withExecutor(NativeDatabase(file));
      late AuthenticatedProfile registered;
      try {
        final firstAuth = LocalAuthService(
          users: firstDb.userDao,
          passwords: passwords,
        );

        registered = await firstAuth.register(
          displayName: 'Persistent Collector',
          email: 'persistent@example.com',
          password: 'Persistent-password-123!',
        );
      } finally {
        await firstDb.close();
      }

      final reopenedDb = AppDatabase.withExecutor(NativeDatabase(file));
      try {
        final reopenedAuth = LocalAuthService(
          users: reopenedDb.userDao,
          passwords: passwords,
        );

        final signedIn = await reopenedAuth.signIn(
          email: 'persistent@example.com',
          password: 'Persistent-password-123!',
        );

        expect(signedIn, registered);
      } finally {
        await reopenedDb.close();
      }
    } finally {
      await directory.delete(recursive: true);
      // Restore an open instance for the shared tearDown.
      db = AppDatabase.withExecutor(NativeDatabase.memory());
    }
  });
  test('renames only the selected profile and preserves login', () async {
    final first = await auth.register(
      displayName: 'First',
      email: 'first@example.com',
      password: 'First-password-123!',
    );
    final second = await auth.register(
      displayName: 'Second',
      email: 'second@example.com',
      password: 'Second-password-123!',
    );

    final updated = await auth.updateDisplayName(
      userId: first.id,
      displayName: '  Updated name  ',
    );

    expect(updated.id, first.id);
    expect(updated.displayName, 'Updated name');
    expect(updated.email, first.email);

    final signedIn = await auth.signIn(
      email: first.email,
      password: 'First-password-123!',
    );
    expect(signedIn, updated);

    final unchanged = await db.userDao.findById(second.id);
    expect(unchanged?.displayName, 'Second');
  });

  test('rejects invalid names without changing the profile', () async {
    final profile = await auth.register(
      displayName: 'Original',
      email: 'original@example.com',
      password: 'Original-password-123!',
    );

    await expectLater(
      auth.updateDisplayName(userId: profile.id, displayName: ' '),
      failsWith(AuthError.missingName),
    );

    await expectLater(
      auth.updateDisplayName(
        userId: profile.id,
        displayName: List.filled(101, 'a').join(),
      ),
      failsWith(AuthError.nameTooLong),
    );

    final stored = await db.userDao.findById(profile.id);
    expect(stored?.displayName, 'Original');
  });

  test('deletes one account while preserving another account', () async {
    final first = await auth.register(
      displayName: 'First',
      email: 'first@example.com',
      password: 'First-password-123!',
    );
    final second = await auth.register(
      displayName: 'Second',
      email: 'second@example.com',
      password: 'Second-password-123!',
    );

    await auth.deleteAccount(first.id);

    expect(await db.userDao.findById(first.id), isNull);

    await expectLater(
      auth.signIn(email: first.email, password: 'First-password-123!'),
      failsWith(AuthError.invalidCredentials),
    );

    final signedIn = await auth.signIn(
      email: second.email,
      password: 'Second-password-123!',
    );
    expect(signedIn, second);
  });

  test('rejects rename and deletion of a missing profile', () async {
    await expectLater(
      auth.updateDisplayName(userId: 999, displayName: 'Nobody'),
      failsWith(AuthError.invalidCredentials),
    );

    await expectLater(
      auth.deleteAccount(999),
      failsWith(AuthError.invalidCredentials),
    );
  });
}
