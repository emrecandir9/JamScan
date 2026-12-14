import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/live_recognition_recovery.dart';
import 'package:jamscan/services/recognition_error.dart';

void main() {
  late DateTime now;
  late LiveRecognitionRecovery recovery;

  setUp(() {
    now = DateTime.utc(2026, 12, 14);

    recovery = LiveRecognitionRecovery(clock: () => now);
  });

  void advance(Duration duration) {
    now = now.add(duration);
  }

  test('initial state allows live frame uploads', () {
    expect(recovery.canUpload, isTrue);
    expect(recovery.unavailable, isFalse);
    expect(recovery.error, isNull);
    expect(recovery.retryNotBefore, isNull);
  });

  test('connection failure preserves the error category', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    expect(recovery.unavailable, isTrue);
    expect(recovery.error?.kind, RecognitionErrorKind.connection);
    expect(recovery.canUpload, isFalse);
  });

  test('connection failure uses the default retry delay', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    advance(const Duration(milliseconds: 1999));

    expect(recovery.canUpload, isFalse);

    advance(const Duration(milliseconds: 1));

    expect(recovery.canUpload, isTrue);
  });

  test('timeout uses the default recovery delay', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.timeout,
        message: 'Timeout',
      ),
    );

    expect(recovery.error?.kind, RecognitionErrorKind.timeout);
    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 2));

    expect(recovery.canUpload, isTrue);
  });

  test('rate limit respects Retry-After', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.rateLimited,
        message: 'Busy',
        statusCode: 429,
        retryAfter: Duration(seconds: 12),
      ),
    );

    advance(const Duration(seconds: 11));

    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 1));

    expect(recovery.canUpload, isTrue);
  });

  test('rate limit without a header uses fallback delay', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.rateLimited,
        message: 'Busy',
      ),
    );

    advance(const Duration(seconds: 4));

    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 1));

    expect(recovery.canUpload, isTrue);
  });

  test('zero Retry-After permits the next suitable frame', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.rateLimited,
        message: 'Busy',
        retryAfter: Duration.zero,
      ),
    );

    expect(recovery.canUpload, isTrue);
    expect(recovery.unavailable, isTrue);
  });

  test('invalid frame uses a longer waiting period', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.invalidImage,
        message: 'Invalid frame',
      ),
    );

    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 2));

    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 3));

    expect(recovery.canUpload, isTrue);
  });

  test('successful response clears the previous failure', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    recovery.recordSuccess();

    expect(recovery.error, isNull);
    expect(recovery.unavailable, isFalse);
    expect(recovery.retryNotBefore, isNull);
    expect(recovery.canUpload, isTrue);
  });

  test('repeated failures update the error category', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    advance(const Duration(seconds: 2));

    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.timeout,
        message: 'Timeout',
      ),
    );

    expect(recovery.error?.kind, RecognitionErrorKind.timeout);
    expect(recovery.canUpload, isFalse);

    advance(const Duration(seconds: 2));

    expect(recovery.canUpload, isTrue);
  });

  test('recovery requires a successful response', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.connection,
        message: 'Offline',
      ),
    );

    advance(const Duration(minutes: 1));

    // The delay allows another request, but does not establish
    // that the server is available again.
    expect(recovery.canUpload, isTrue);
    expect(recovery.unavailable, isTrue);

    recovery.recordSuccess();

    expect(recovery.unavailable, isFalse);
  });

  test('reset clears the previous camera session failure', () {
    recovery.recordFailure(
      const RecognitionException(
        kind: RecognitionErrorKind.rateLimited,
        message: 'Busy',
        retryAfter: Duration(minutes: 1),
      ),
    );

    recovery.reset();

    expect(recovery.canUpload, isTrue);
    expect(recovery.unavailable, isFalse);
    expect(recovery.error, isNull);
    expect(recovery.retryNotBefore, isNull);
  });
}
