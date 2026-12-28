import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jamscan/services/recognition_error.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/vision/geometry.dart';

const scanBody = {
  'covers': [
    {
      'release_id': 249504,
      'artist': 'The Beatles',
      'title': 'Abbey Road',
      'year': 1969,
      'quad': [
        [0.1, 0.2],
        [0.6, 0.2],
        [0.6, 0.5],
        [0.1, 0.5],
      ],
      'method': 'geometry',
      'score': 182,
    },
    {
      'release_id': '1873013',
      'artist': 'Pink Floyd',
      'title': 'The Dark Side Of The Moon',
      'year': null,
      'quad': [
        [0.5, 0.6],
        [0.9, 0.6],
        [0.9, 0.9],
        [0.5, 0.9],
      ],
      'method': 'appearance',
      'score': 0.83,
    },
  ],
  'timings_ms': {'features': 30},
};

void main() {
  test('uploads the frame and parses every cover found', () async {
    late http.BaseRequest sent;
    late String body;
    final client = MockClient((request) async {
      sent = request;
      body = latin1.decode(request.bodyBytes);
      return http.Response(jsonEncode(scanBody), 200);
    });
    final api = HttpFrameScanApi(
      Uri.parse('http://10.0.2.2:8000/'),
      client: client,
    );

    final covers = await api.scan(Uint8List.fromList([0xFF, 0xD8, 0xFF]));

    expect(sent.method, 'POST');
    expect(sent.url.toString(), 'http://10.0.2.2:8000/scans');
    expect(body, contains('name="image"; filename="frame.jpg"'));
    expect(covers, hasLength(2));
    expect(covers[0].release.releaseId, '249504');
    expect(covers[0].release.title, 'Abbey Road');
    expect(covers[0].release.year, 1969);
    expect(covers[0].method, ScanMethod.geometry);
    expect(covers[0].corners, const [
      Point2(0.1, 0.2),
      Point2(0.6, 0.2),
      Point2(0.6, 0.5),
      Point2(0.1, 0.5),
    ]);
    expect(covers[1].release.year, isNull);
    expect(covers[1].method, ScanMethod.appearance);
  });

  test('a frame with no known cover gives an empty list', () async {
    final api = HttpFrameScanApi(
      Uri.parse('http://host/'),
      client: MockClient(
        (_) async => http.Response('{"covers": [], "timings_ms": {}}', 200),
      ),
    );

    expect(await api.scan(Uint8List(3)), isEmpty);
  });

  group('failures become RecognitionUnavailableException', () {
    Future<void> expectUnavailable(MockClient client, {Duration? timeout}) {
      final api = HttpFrameScanApi(
        Uri.parse('http://host/'),
        client: client,
        timeout: timeout ?? const Duration(seconds: 10),
      );
      return expectLater(
        api.scan(Uint8List(3)),
        throwsA(isA<RecognitionUnavailableException>()),
      );
    }

    test('server error', () async {
      await expectUnavailable(
        MockClient((_) async => http.Response('{"detail":"no index"}', 503)),
      );
    });

    test('not JSON', () async {
      await expectUnavailable(
        MockClient((_) async => http.Response('not json', 200)),
      );
    });

    test('a quad without four corners', () async {
      final broken = {
        'covers': [
          {
            'release_id': 1,
            'quad': [
              [0.1, 0.2],
            ],
            'method': 'geometry',
          },
        ],
      };
      await expectUnavailable(
        MockClient((_) async => http.Response(jsonEncode(broken), 200)),
      );
    });

    test('a corner without two numbers', () async {
      final broken = {
        'covers': [
          {
            'release_id': 1,
            'quad': [
              [0.1],
              [0.2],
              [0.3],
              [0.4],
            ],
            'method': 'geometry',
          },
        ],
      };
      await expectUnavailable(
        MockClient((_) async => http.Response(jsonEncode(broken), 200)),
      );
    });

    test('a cover without a release id', () async {
      final broken = {
        'covers': [
          {
            'quad': [
              [0, 0],
              [1, 0],
              [1, 1],
              [0, 1],
            ],
            'method': 'geometry',
          },
        ],
      };
      await expectUnavailable(
        MockClient((_) async => http.Response(jsonEncode(broken), 200)),
      );
    });

    test('connection refused', () async {
      await expectUnavailable(
        MockClient((_) => throw http.ClientException('connection refused')),
      );
    });

    test('timeout', () async {
      await expectUnavailable(
        MockClient((_) => Completer<http.Response>().future),
        timeout: const Duration(milliseconds: 50),
      );
    });
  });

  test('the offline stand-in now and then finds a mock album', () async {
    final api = MockFrameScanApi(delay: Duration.zero, every: 3);

    final answers = [for (var i = 0; i < 6; i++) await api.scan(Uint8List(0))];

    expect(answers.map((a) => a.length), [0, 0, 1, 0, 0, 1]);
    expect(
      answers[2].single.release.releaseId,
      isNot(answers[5].single.release.releaseId),
    );
  });
  group('S3-08 typed frame recognition failures', () {
    test('connection failures preserve their category', () async {
      final api = HttpFrameScanApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async => throw http.ClientException('Connection refused'),
        ),
      );

      await expectLater(
        api.scan(Uint8List(3)),
        throwsA(
          isA<RecognitionException>().having(
            (error) => error.kind,
            'kind',
            RecognitionErrorKind.connection,
          ),
        ),
      );
    });

    test('rate limits preserve Retry-After', () async {
      final api = HttpFrameScanApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async => http.Response(
            '{"detail":"Busy"}',
            429,
            headers: {'retry-after': '8'},
          ),
        ),
      );

      await expectLater(
        api.scan(Uint8List(3)),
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
                const Duration(seconds: 8),
              ),
        ),
      );
    });

    test('malformed response is not a no-match result', () async {
      final api = HttpFrameScanApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async => http.Response('{"covers":"invalid"}', 200),
        ),
      );

      await expectLater(
        api.scan(Uint8List(3)),
        throwsA(
          isA<RecognitionException>().having(
            (error) => error.kind,
            'kind',
            RecognitionErrorKind.invalidResponse,
          ),
        ),
      );
    });
  });
}
