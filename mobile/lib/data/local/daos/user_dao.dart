import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables.dart';

part 'user_dao.g.dart';

@DriftAccessor(tables: [Users])
class UserDao extends DatabaseAccessor<AppDatabase> with _$UserDaoMixin {
  UserDao(super.db);

  static String normalizeEmail(String email) => email.trim().toLowerCase();

  Future<User?> findByEmail(String email) {
    return (select(users)
          ..where((user) => user.email.equals(normalizeEmail(email))))
        .getSingleOrNull();
  }

  Future<User?> findById(int userId) {
    return (select(
      users,
    )..where((user) => user.id.equals(userId))).getSingleOrNull();
  }

  /// Accepts an encoded password hash, never a plaintext password.
  /// Validation and hashing belong to the authentication service.
  Future<int> createUser({
    required String displayName,
    required String email,
    required String passwordHash,
  }) {
    return into(users).insert(
      UsersCompanion.insert(
        displayName: displayName.trim(),
        email: normalizeEmail(email),
        passwordHash: passwordHash,
      ),
    );
  }

  /// Deletes the profile and its dependent lists and history.
  /// Shared album metadata remains in the database.
  Future<int> deleteUser(int userId) {
    return (delete(users)..where((user) => user.id.equals(userId))).go();
  }

  Future<int> updateDisplayName({
    required int userId,
    required String displayName,
  }) {
    return (update(users)..where((user) => user.id.equals(userId))).write(
      UsersCompanion(displayName: Value(displayName.trim())),
    );
  }
}
