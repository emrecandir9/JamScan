import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import '../data/local/daos/session_dao.dart';
import 'local_auth_service.dart';
import 'session_token_store.dart';

class LocalSessionService {
  LocalSessionService(this._sessions, this._tokens);

  final SessionDao _sessions;
  final SessionTokenStore _tokens;

  Future<void> _pending = Future<void>.value();

  /// Creates the installation's only active session.
  ///
  /// The previous session is revoked first. If creating the new session
  /// fails, the user must sign in again.
  Future<void> start(int userId) {
    return _serialize(() async {
      await _sessions.revokeAll();
      await _tokens.clear();

      final random = Random.secure();
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      final token = base64UrlEncode(bytes);
      final digest = await _digest(token);

      // Store the secret first. Until SQLite contains its digest, this
      // token cannot restore a session.
      await _tokens.write(token);

      try {
        await _sessions.replaceSession(userId: userId, tokenHash: digest);
      } catch (_) {
        // Remove the orphan token when possible. Even if removal fails,
        // it cannot authenticate without a matching database session.
        await _tokens.clear();
        rethrow;
      }
    });
  }

  /// Restores only a valid token associated with an existing profile.
  ///
  /// Storage failures propagate; callers must not treat them as a
  /// successful restoration.
  Future<AuthenticatedProfile?> restore() {
    return _serialize(() async {
      final token = await _tokens.read();

      if (token == null) {
        await _sessions.revokeAll();
        return null;
      }

      if (!_isValidToken(token)) {
        await _sessions.revokeAll();
        await _tokens.clear();
        return null;
      }

      final user = await _sessions.findUserForTokenHash(await _digest(token));

      if (user == null) {
        await _sessions.revokeAll();
        await _tokens.clear();
        return null;
      }

      return (id: user.id, displayName: user.displayName, email: user.email);
    });
  }

  /// Revokes access before removing the secure token.
  ///
  /// If secure-token deletion fails, a leftover token cannot restore
  /// the revoked SQLite session.
  Future<void> end() {
    return _serialize(() async {
      await _sessions.revokeAll();
      await _tokens.clear();
    });
  }

  /// Keeps operations ordered, including after an earlier failure.
  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());

    // The caller receives the original failure. The queue itself recovers
    // so a later logout or retry can still run.
    _pending = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );

    return result;
  }

  static Future<String> _digest(String token) async {
    final hash = await Sha256().hash(utf8.encode(token));
    return hash.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  static bool _isValidToken(String token) {
    // A canonical base64url encoding of exactly 32 random bytes.
    if (token.length != 44) return false;

    try {
      final bytes = base64Url.decode(token);
      return bytes.length == 32 && base64UrlEncode(bytes) == token;
    } on FormatException {
      return false;
    }
  }
}
