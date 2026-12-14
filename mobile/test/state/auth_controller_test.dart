import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/password_hasher.dart';
import 'package:jamscan/state/auth_controller.dart';

void main() {
  late AppDatabase db;
  late AuthController auth;

  setUp(() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    auth = AuthController.persistent(
      LocalAuthService(
        users: db.userDao,
        passwords: const Argon2PasswordHasher(),
      ),
    );
  });

  tearDown(() async {
    auth.dispose();
    await db.close();
  });

  Future<void> registerUser() async {
    final error = await auth.register(
      displayName: 'Collector',
      email: 'collector@example.com',
      password: 'Strong-password-123!',
    );
    expect(error, isNull);
  }

  test('starts as a guest without creating a demo account', () async {
    expect(auth.isSignedIn, isFalse);
    expect(auth.user, isNull);
    expect(await db.select(db.users).get(), isEmpty);
    // The login screen therefore does not offer demo credentials (S3-02).
    expect(auth.hasDemoAccount, isFalse);
  });

  test('registration exposes the actual database profile ID', () async {
    await registerUser();

    final stored = await db.userDao.findByEmail('collector@example.com');
    expect(stored, isNotNull);
    expect(auth.isSignedIn, isTrue);
    expect(auth.user?.id, stored!.id);
    expect(auth.user?.displayName, 'Collector');
  });

  test('logout preserves the account and allows login again', () async {
    await registerUser();
    final originalId = auth.user!.id;

    expect(await auth.signOut(), isNull);

    expect(auth.isSignedIn, isFalse);
    expect(auth.user, isNull);
    expect(await db.userDao.findById(originalId), isNotNull);

    final error = await auth.signIn(
      email: ' COLLECTOR@EXAMPLE.COM ',
      password: 'Strong-password-123!',
    );

    expect(error, isNull);
    expect(auth.user?.id, originalId);
  });

  test('incorrect password leaves a guest signed out', () async {
    await registerUser();
    expect(await auth.signOut(), isNull);

    final error = await auth.signIn(
      email: 'collector@example.com',
      password: 'Wrong-password-123!',
    );

    expect(error, AuthError.invalidCredentials);
    expect(auth.user, isNull);
  });

  test('renaming updates both the controller and the database', () async {
    await registerUser();
    final originalId = auth.user!.id;

    final error = await auth.updateDisplayName('  Updated Collector  ');

    expect(error, isNull);
    expect(auth.user?.id, originalId);
    expect(auth.user?.displayName, 'Updated Collector');

    final stored = await db.userDao.findById(originalId);
    expect(stored?.displayName, 'Updated Collector');
  });

  test('deleting the account removes it and signs out', () async {
    await registerUser();
    final originalId = auth.user!.id;

    final error = await auth.deleteAccount();

    expect(error, isNull);
    expect(auth.user, isNull);
    expect(await db.userDao.findById(originalId), isNull);

    final loginError = await auth.signIn(
      email: 'collector@example.com',
      password: 'Strong-password-123!',
    );
    expect(loginError, AuthError.invalidCredentials);
  });
}
