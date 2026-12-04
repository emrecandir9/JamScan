import 'package:drift/native.dart' show SqliteException;

import '../data/local/daos/user_dao.dart';
import '../models/auth_error.dart';
import 'password_hasher.dart';

/// Public profile information. Never contains credentials.
typedef AuthenticatedProfile = ({int id, String displayName, String email});

/// An expected authentication failure that the UI can translate.
class AuthFailure implements Exception {
  const AuthFailure(this.error);

  final AuthError error;
}

class LocalAuthService {
  LocalAuthService({required UserDao users, required PasswordHasher passwords})
    : // Keep public named parameters while storing private fields.
      // ignore: prefer_initializing_formals
      _users = users,
      // ignore: prefer_initializing_formals
      _passwords = passwords;

  static const minPasswordLength = 8;
  static const maxDisplayNameLength = 100;

  final UserDao _users;
  final PasswordHasher _passwords;

  Future<AuthenticatedProfile> register({
    required String displayName,
    required String email,
    required String password,
  }) async {
    final name = displayName.trim();
    final normalizedEmail = UserDao.normalizeEmail(email);

    if (name.isEmpty) {
      throw const AuthFailure(AuthError.missingName);
    }
    if (name.length > maxDisplayNameLength) {
      throw const AuthFailure(AuthError.nameTooLong);
    }
    if (!_looksLikeEmail(normalizedEmail)) {
      throw const AuthFailure(AuthError.invalidEmail);
    }
    if (password.length < minPasswordLength) {
      throw const AuthFailure(AuthError.weakPassword);
    }

    if (await _users.findByEmail(normalizedEmail) != null) {
      throw const AuthFailure(AuthError.emailTaken);
    }

    // Hash before opening a database write transaction.
    final encodedHash = await _passwords.hash(password);

    final int id;
    try {
      id = await _users.createUser(
        displayName: name,
        email: normalizedEmail,
        passwordHash: encodedHash,
      );
    } on SqliteException catch (error) {
      // Another registration may have inserted this email while hashing.
      if (error.extendedResultCode == 2067 &&
          await _users.findByEmail(normalizedEmail) != null) {
        throw const AuthFailure(AuthError.emailTaken);
      }
      rethrow;
    }

    return (id: id, displayName: name, email: normalizedEmail);
  }

  Future<AuthenticatedProfile> signIn({
    required String email,
    required String password,
  }) async {
    final user = await _users.findByEmail(email);

    if (user == null) {
      throw const AuthFailure(AuthError.invalidCredentials);
    }

    final valid = await _passwords.verify(password, user.passwordHash);
    if (!valid) {
      throw const AuthFailure(AuthError.invalidCredentials);
    }

    return (id: user.id, displayName: user.displayName, email: user.email);
  }

  static bool _looksLikeEmail(String email) {
    return RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email);
  }
}
