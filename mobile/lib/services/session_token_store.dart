import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Stores the random session token, never the user's password.
abstract interface class SessionTokenStore {
  Future<String?> read();

  Future<void> write(String token);

  Future<void> clear();
}

class SecureSessionTokenStore implements SessionTokenStore {
  SecureSessionTokenStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const _key = 'jamscan.session.token.v1';

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read() {
    return _storage.read(key: _key);
  }

  @override
  Future<void> write(String token) {
    if (token.isEmpty) {
      throw ArgumentError('Session token must not be empty');
    }
    return _storage.write(key: _key, value: token);
  }

  @override
  Future<void> clear() {
    return _storage.delete(key: _key);
  }
}
