import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:jamscan/services/recognition_error.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/recognition_api.dart';

const matchBody = {
  'decision': 'match',
  'candidates': [
    {
      'release_id': '12643712',
      'artist': 'Fleetwood Mac',
      'title': 'Rumours',
      'year': 1977,
      'score': 0.9,
    },
  ],
  'quality': {'sharpness': 72.0, 'brightness': 116.1},
  'model_id': 'dinov2-small/cls/v1',
  'timings_ms': {'preprocess': 5.8, 'embed': 18.6, 'search': 0.1},
};

void main() {
  group('HttpRecognitionApi', () {
    test('uploads the crop and parses a match', () async {
      late http.BaseRequest sent;
      late String body;
      final client = MockClient((request) async {
        sent = request;
        body = latin1.decode(request.bodyBytes);
        return http.Response(jsonEncode(matchBody), 200);
      });
      final api = HttpRecognitionApi(
        Uri.parse('http://10.0.2.2:8000/'),
        client: client,
      );

      final result = await api.recognize(
        Uint8List.fromList([0xFF, 0xD8, 0xFF]),
        skipQualityCheck: true,
      );

      expect(sent.method, 'POST');
      expect(sent.url.toString(), 'http://10.0.2.2:8000/recognitions');
      expect(body, contains('name="image"; filename="cover.jpg"'));
      expect(body, contains('name="skip_quality_check"'));
      expect(body, contains('true'));
      expect(result.decision, ApiDecision.match);
      expect(result.candidates.single.releaseId, '12643712');
      expect(result.candidates.single.year, 1977);
    });

    test('maps every decision', () {
      for (final (name, decision) in [
        ('match', ApiDecision.match),
        ('needs_review', ApiDecision.needsReview),
        ('no_match', ApiDecision.noMatch),
        ('poor_quality', ApiDecision.poorQuality),
      ]) {
        expect(
          parseRecognition({'decision': name, 'candidates': []}).decision,
          decision,
        );
      }
      expect(
        () => parseRecognition({'decision': 'maybe', 'candidates': []}),
        throwsFormatException,
      );
    });

    test('server errors, bad bodies and timeouts mean unavailable', () async {
      Future<void> expectUnavailable(MockClient client, {Duration? timeout}) {
        final api = HttpRecognitionApi(
          Uri.parse('http://backend/'),
          client: client,
          timeout: timeout ?? const Duration(seconds: 5),
        );
        return expectLater(
          api.recognize(Uint8List(1)),
          throwsA(isA<RecognitionUnavailableException>()),
        );
      }

      await expectUnavailable(
        MockClient((_) async => http.Response('{"detail":"no model"}', 503)),
      );
      await expectUnavailable(
        MockClient((_) async => http.Response('not json', 200)),
      );
      await expectUnavailable(
        MockClient((_) => throw http.ClientException('connection refused')),
      );
      await expectUnavailable(
        MockClient((_) => Completer<http.Response>().future),
        timeout: const Duration(milliseconds: 50),
      );
    });
  });
  group('S3-08 typed recognition failures', () {
    test('HTTP 503 is classified as unavailable', () async {
      final api = HttpRecognitionApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async => http.Response('{"detail":"Model unavailable"}', 503),
        ),
      );

      await expectLater(
        api.recognize(Uint8List(3)),
        throwsA(
          isA<RecognitionException>()
              .having(
                (error) => error.kind,
                'kind',
                RecognitionErrorKind.unavailable,
              )
              .having((error) => error.statusCode, 'statusCode', 503),
        ),
      );
    });

    test('malformed candidate types are invalid responses', () async {
      final api = HttpRecognitionApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async =>
              http.Response('{"decision":"match","candidates":[42]}', 200),
        ),
      );

      await expectLater(
        api.recognize(Uint8List(3)),
        throwsA(
          isA<RecognitionException>().having(
            (error) => error.kind,
            'kind',
            RecognitionErrorKind.invalidResponse,
          ),
        ),
      );
    });

    test('a valid no-match response is not an exception', () async {
      final api = HttpRecognitionApi(
        Uri.parse('http://backend/'),
        client: MockClient(
          (_) async =>
              http.Response('{"decision":"no_match","candidates":[]}', 200),
        ),
      );

      final result = await api.recognize(Uint8List(3));

      expect(result.decision, ApiDecision.noMatch);
      expect(result.candidates, isEmpty);
    });
  });
}
