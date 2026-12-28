import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/password_hasher.dart';

void main() {
  const hasher = Argon2PasswordHasher();
  const password = 'Test-password-123!';
  late String encoded;

  setUpAll(() async {
    encoded = await hasher.hash(password);
  });

  test('accepts the correct password and rejects an incorrect one', () async {
    expect(await hasher.verify(password, encoded), isTrue);
    expect(await hasher.verify('Wrong-password-123!', encoded), isFalse);
  });

  test('uses a fresh salt for the same password', () async {
    final second = await hasher.hash(password);
    final firstRecord = jsonDecode(encoded) as Map<String, dynamic>;
    final secondRecord = jsonDecode(second) as Map<String, dynamic>;

    expect(secondRecord['salt'], isNot(firstRecord['salt']));
    expect(secondRecord['hash'], isNot(firstRecord['hash']));
    expect(await hasher.verify(password, second), isTrue);
  });

  test('stores the algorithm settings without the plaintext password', () {
    final record = jsonDecode(encoded) as Map<String, dynamic>;

    expect(encoded.contains(password), isFalse);
    expect(record['format'], 1);
    expect(record['algorithm'], 'argon2id');
    expect(record['version'], 19);
    expect(record['memory'], 19456);
    expect(record['iterations'], 2);
    expect(record['parallelism'], 1);
    expect(base64Decode(record['salt'] as String), hasLength(16));
    expect(base64Decode(record['hash'] as String), hasLength(32));
  });

  test('preserves Unicode and leading and trailing spaces', () async {
    const exactPassword = '  Música-🎵-contraseña  ';
    final hash = await hasher.hash(exactPassword);

    expect(await hasher.verify(exactPassword, hash), isTrue);
    expect(await hasher.verify(exactPassword.trim(), hash), isFalse);
  });

  test('rejects malformed stored records without throwing', () async {
    for (final value in [
      '',
      'not-json',
      'null',
      '[]',
      '{}',
      '123',
      'true',
      jsonEncode('text'),
      List.filled(1025, 'x').join(),
    ]) {
      expect(
        await hasher.verify(password, value),
        isFalse,
        reason: 'Malformed record should be rejected',
      );
    }
  });

  test('rejects unsupported settings and invalid salt or hash', () async {
    final record = jsonDecode(encoded) as Map<String, dynamic>;

    final invalidChanges = <Map<String, dynamic>>[
      {'format': 2},
      {'algorithm': 'sha256'},
      {'version': 16},
      {'memory': 1},
      {'memory': 999999999},
      {'iterations': 0},
      {'parallelism': 2},
      {'salt': null},
      {'salt': '%%%'},
      {
        'salt': base64Encode([1, 2, 3]),
      },
      {'hash': 123},
      {'hash': '%%%'},
      {
        'hash': base64Encode([1, 2, 3]),
      },
    ];

    for (final change in invalidChanges) {
      final invalid = jsonEncode({...record, ...change});
      expect(await hasher.verify(password, invalid), isFalse);
    }
  });

  test('rejects a modified digest of the correct length', () async {
    final record = jsonDecode(encoded) as Map<String, dynamic>;
    final digest = base64Decode(record['hash'] as String);
    digest[0] ^= 1;

    final modified = jsonEncode({...record, 'hash': base64Encode(digest)});

    expect(await hasher.verify(password, modified), isFalse);
  });
}
