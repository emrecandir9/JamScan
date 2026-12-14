import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/services/recognition_http.dart';

void main() {
  final uri = Uri.parse('http://backend/scans');

  Future<http.Response> send(
    http.Client client, {
    Duration timeout = const Duration(seconds: 1),
  }) {
    return RecognitionHttp.send(
      client: client,
      request: http.Request('POST', uri),
      timeout: timeout,
    );
  }

  group('RecognitionHttp successful responses', () {
    test('HTTP 200 is returned without modification', () async {
      final client = MockClient(
        (_) async => http.Response('{"covers":[]}', 200),
      );

      final response = await send(client);

      expect(response.statusCode, 200);
      expect(response.body, '{"covers":[]}');
    });
  });

  group('RecognitionHttp network failures', () {
    test('connection failure is correctly classified', () async {
      final client = MockClient(
        (_) async => throw http.ClientException('Connection refused'),
      );

      await expectLater(
        send(client),
        throwsA(
          isA<RecognitionUnavailableException>()
              .having(
                (error) => error.kind,
                'kind',
                RecognitionErrorKind.connection,
              )
              .having((error) => error.retryable, 'retryable', isTrue),
        ),
      );
    });

    test('socket failure is correctly classified', () async {
      final client = MockClient(
        (_) async => throw const SocketException('Network unreachable'),
      );

      await expectLater(
        send(client),
        throwsA(
          isA<RecognitionException>().having(
            (error) => error.kind,
            'kind',
            RecognitionErrorKind.connection,
          ),
        ),
      );
    });

    test('request timeout is correctly classified', () async {
      final client = MockClient((_) => Completer<http.Response>().future);

      await expectLater(
        send(client, timeout: const Duration(milliseconds: 20)),
        throwsA(
          isA<RecognitionException>()
              .having(
                (error) => error.kind,
                'kind',
                RecognitionErrorKind.timeout,
              )
              .having((error) => error.retryable, 'retryable', isTrue),
        ),
      );
    });
  });

  group('RecognitionHttp status classification', () {
    final cases = <int, (RecognitionErrorKind, bool)>{
      400: (RecognitionErrorKind.requestRejected, false),
      401: (RecognitionErrorKind.requestRejected, false),
      403: (RecognitionErrorKind.requestRejected, false),
      404: (RecognitionErrorKind.requestRejected, false),
      408: (RecognitionErrorKind.timeout, true),
      413: (RecognitionErrorKind.invalidImage, false),
      415: (RecognitionErrorKind.invalidImage, false),
      422: (RecognitionErrorKind.invalidImage, false),
      429: (RecognitionErrorKind.rateLimited, true),
      500: (RecognitionErrorKind.serverError, true),
      502: (RecognitionErrorKind.unavailable, true),
      503: (RecognitionErrorKind.unavailable, true),
      504: (RecognitionErrorKind.unavailable, true),
    };

    for (final entry in cases.entries) {
      test('HTTP ${entry.key} is correctly classified', () async {
        final status = entry.key;
        final (kind, retryable) = entry.value;

        final client = MockClient(
          (_) async => http.Response('{"detail":"Test error"}', status),
        );

        await expectLater(
          send(client),
          throwsA(
            isA<RecognitionException>()
                .having((error) => error.kind, 'kind', kind)
                .having((error) => error.statusCode, 'statusCode', status)
                .having((error) => error.retryable, 'retryable', retryable),
          ),
        );
      });
    }
  });

  group('RecognitionHttp Retry-After', () {
    test('HTTP 429 preserves Retry-After seconds', () async {
      final client = MockClient(
        (_) async => http.Response(
          '{"detail":"Rate limited"}',
          429,
          headers: {'retry-after': '10'},
        ),
      );

      await expectLater(
        send(client),
        throwsA(
          isA<RecognitionException>()
              .having(
                (error) => error.kind,
                'kind',
                RecognitionErrorKind.rateLimited,
              )
              .having(
                (error) => error.retryAfter,
                'retryAfter',
                const Duration(seconds: 10),
              ),
        ),
      );
    });

    test('parses Retry-After seconds', () {
      expect(
        RecognitionHttp.parseRetryAfter('15'),
        const Duration(seconds: 15),
      );
    });

    test('parses zero seconds', () {
      expect(RecognitionHttp.parseRetryAfter('0'), Duration.zero);
    });

    test('parses a future HTTP date', () {
      final future = DateTime.now().toUtc().add(const Duration(seconds: 30));

      final result = RecognitionHttp.parseRetryAfter(HttpDate.format(future));

      expect(result, isNotNull);
      expect(result!.inSeconds, inInclusiveRange(28, 30));
    });

    test('a past HTTP date gives no waiting period', () {
      final past = DateTime.now().toUtc().subtract(const Duration(minutes: 5));

      expect(
        RecognitionHttp.parseRetryAfter(HttpDate.format(past)),
        Duration.zero,
      );
    });

    test('missing or malformed headers are ignored', () {
      expect(RecognitionHttp.parseRetryAfter(null), isNull);

      expect(RecognitionHttp.parseRetryAfter(''), isNull);

      expect(RecognitionHttp.parseRetryAfter('invalid'), isNull);

      expect(RecognitionHttp.parseRetryAfter('-10'), isNull);
    });
  });

  group('RecognitionHttp invalid responses', () {
    test('malformed response is retryable', () {
      final error = RecognitionHttp.invalidResponse('Malformed JSON');

      expect(error.kind, RecognitionErrorKind.invalidResponse);
      expect(error.retryable, isTrue);
      expect(error.statusCode, 200);
    });
  });

  group('S3-08 structured backend errors', () {
  test('invalid request is distinct from invalid image', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "invalid_request",
            "message": "Missing image field.",
            "retryable": false
          }
        }
        ''',
        422,
      ),
    );

    expect(error.kind, RecognitionErrorKind.requestRejected);
    expect(error.retryable, isFalse);
    expect(error.statusCode, 422);
    expect(error.reason, 'Missing image field.');
  });

  test('invalid image keeps its specific category', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "invalid_image",
            "message": "Image could not be decoded.",
            "retryable": false
          }
        }
        ''',
        422,
      ),
    );

    expect(error.kind, RecognitionErrorKind.invalidImage);
    expect(error.retryable, isFalse);
  });

  test('structured server failure remains retryable', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "recognition_failed",
            "message": "Recognition failed.",
            "retryable": true
          }
        }
        ''',
        500,
      ),
    );

    expect(error.kind, RecognitionErrorKind.serverError);
    expect(error.retryable, isTrue);
    expect(error.statusCode, 500);
  });

  test('structured rate limit preserves retry information', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "rate_limited",
            "message": "Service is busy.",
            "retryable": true
          }
        }
        ''',
        429,
        headers: {'retry-after': '12'},
      ),
    );

    expect(error.kind, RecognitionErrorKind.rateLimited);
    expect(error.retryable, isTrue);
    expect(error.retryAfter, const Duration(seconds: 12));
  });

  test('unknown error codes fall back to HTTP status', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "future_error_code",
            "message": "Service unavailable.",
            "retryable": true
          }
        }
        ''',
        503,
      ),
    );

    expect(error.kind, RecognitionErrorKind.unavailable);
    expect(error.retryable, isTrue);
  });

  test('legacy backend responses are still supported', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '{"detail":"Model not configured"}',
        503,
      ),
    );

    expect(error.kind, RecognitionErrorKind.unavailable);
    expect(error.retryable, isTrue);
  });

  test('non-JSON error responses use HTTP status', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '<html>Bad gateway</html>',
        502,
      ),
    );

    expect(error.kind, RecognitionErrorKind.unavailable);
    expect(error.retryable, isTrue);
  });

  test('inconsistent backend code cannot override HTTP status', () {
    final error = RecognitionHttp.classifyResponse(
      http.Response(
        '''
        {
          "detail": {
            "code": "invalid_image",
            "message": "Unexpected error.",
            "retryable": false
          }
        }
        ''',
        503,
      ),
    );

    expect(error.kind, RecognitionErrorKind.unavailable);
    expect(error.retryable, isTrue);
  });
});
}
