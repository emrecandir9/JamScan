import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

abstract interface class PasswordHasher {
  Future<String> hash(String password);

  Future<bool> verify(String password, String encodedHash);
}

class Argon2PasswordHasher implements PasswordHasher {
  const Argon2PasswordHasher();

  static const _memory = 19456;
  static const _iterations = 2;
  static const _parallelism = 1;
  static const _hashLength = 32;
  static const _saltLength = 16;

  @override
  Future<String> hash(String password) {
    return Isolate.run(() async {
      final random = Random.secure();
      final salt = List<int>.generate(_saltLength, (_) => random.nextInt(256));
      final digest = await _derive(password, salt);

      // Application-specific, versioned storage format.
      return jsonEncode({
        'format': 1,
        'algorithm': 'argon2id',
        'version': 19,
        'memory': _memory,
        'iterations': _iterations,
        'parallelism': _parallelism,
        'salt': base64Encode(salt),
        'hash': base64Encode(digest),
      });
    });
  }

  @override
  Future<bool> verify(String password, String encodedHash) {
    return Isolate.run(() async {
      // Reject malformed records before running expensive hashing.
      if (encodedHash.length > 1024) return false;

      final Object? decoded;
      try {
        decoded = jsonDecode(encodedHash);
      } on FormatException {
        return false;
      }

      if (decoded is! Map<String, dynamic>) return false;

      // Only accept the supported format and work factors.
      // Future parameter changes need an explicit compatibility path.
      if (decoded['format'] != 1 ||
          decoded['algorithm'] != 'argon2id' ||
          decoded['version'] != 19 ||
          decoded['memory'] != _memory ||
          decoded['iterations'] != _iterations ||
          decoded['parallelism'] != _parallelism) {
        return false;
      }

      final saltText = decoded['salt'];
      final hashText = decoded['hash'];
      if (saltText is! String || hashText is! String) return false;

      final List<int> salt;
      final List<int> expected;
      try {
        salt = base64Decode(saltText);
        expected = base64Decode(hashText);
      } on FormatException {
        return false;
      }

      if (salt.length != _saltLength || expected.length != _hashLength) {
        return false;
      }

      final actual = await _derive(password, salt);

      // Hash equality uses the package's constant-time byte comparison.
      return Hash(actual) == Hash(expected);
    });
  }

  static Future<List<int>> _derive(String password, List<int> salt) async {
    final algorithm = Argon2id(
      memory: _memory,
      iterations: _iterations,
      parallelism: _parallelism,
      hashLength: _hashLength,
    );

    final key = await algorithm.deriveKey(
      secretKey: SecretKey(utf8.encode(password)),
      nonce: salt,
    );

    return key.extractBytes();
  }
}
