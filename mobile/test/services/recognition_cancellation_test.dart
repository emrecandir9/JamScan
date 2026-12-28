import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/recognition_error.dart';

/// Simulates an HTTP client that observes per-request abort signals.
class AbortRecordingClient extends http.BaseClient {
  final requests = <http.BaseRequest>[];

  int aborted = 0;
  bool closed = false;

  bool respondImmediately = false;
  String responseBody = '{"covers":[]}';

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);

    if (respondImmediately) {
      return http.StreamedResponse(Stream.value(responseBody.codeUnits), 200);
    }

    final response = Completer<http.StreamedResponse>();

    if (request is http.AbortableMultipartRequest) {
      final trigger = request.abortTrigger;

      if (trigger != null) {
        unawaited(
          trigger.then<void>((_) {
            aborted++;

            if (!response.isCompleted) {
              response.completeError(http.ClientException('Request aborted'));
            }
          }),
        );
      }
    }

    return response.future;
  }

  @override
  void close() {
    closed = true;
  }
}

void main() {
  final baseUrl = Uri.parse('http://backend/');

  test('frame recognition timeout aborts the request', () async {
    final client = AbortRecordingClient();
    addTearDown(client.close);

    final api = HttpFrameScanApi(
      baseUrl,
      client: client,
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(
      api.scan(Uint8List(3)),
      throwsA(
        isA<RecognitionException>().having(
          (error) => error.kind,
          'kind',
          RecognitionErrorKind.timeout,
        ),
      ),
    );

    await Future<void>.delayed(Duration.zero);

    expect(client.requests, hasLength(1));

    expect(client.requests.single, isA<http.AbortableMultipartRequest>());

    expect(client.aborted, 1);
    expect(client.closed, isFalse);
  });

  test('legacy recognition timeout aborts the request', () async {
    final client = AbortRecordingClient();
    addTearDown(client.close);

    final api = HttpRecognitionApi(
      baseUrl,
      client: client,
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(
      api.recognize(Uint8List(3)),
      throwsA(
        isA<RecognitionException>().having(
          (error) => error.kind,
          'kind',
          RecognitionErrorKind.timeout,
        ),
      ),
    );

    await Future<void>.delayed(Duration.zero);

    expect(client.aborted, 1);
    expect(client.closed, isFalse);
  });

  test('frame recognition recovers after an aborted request', () async {
    final client = AbortRecordingClient();
    addTearDown(client.close);

    final api = HttpFrameScanApi(
      baseUrl,
      client: client,
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(
      api.scan(Uint8List(3)),
      throwsA(isA<RecognitionException>()),
    );

    await Future<void>.delayed(Duration.zero);

    expect(client.aborted, 1);

    // Simulate backend recovery.
    client.respondImmediately = true;

    final result = await api.scan(Uint8List(3));

    expect(result, isEmpty);
    expect(client.requests, hasLength(2));
    expect(client.aborted, 1);
    expect(client.closed, isFalse);
  });

  test('successful requests do not trigger cancellation', () async {
    final client = AbortRecordingClient()..respondImmediately = true;

    addTearDown(client.close);

    final api = HttpFrameScanApi(
      baseUrl,
      client: client,
      timeout: const Duration(milliseconds: 50),
    );

    final result = await api.scan(Uint8List(3));

    expect(result, isEmpty);

    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(client.aborted, 0);
    expect(client.closed, isFalse);
  });

  test('aborting one request does not close the shared client', () async {
    final client = AbortRecordingClient();
    addTearDown(client.close);

    final frameApi = HttpFrameScanApi(
      baseUrl,
      client: client,
      timeout: const Duration(milliseconds: 50),
    );

    await expectLater(
      frameApi.scan(Uint8List(3)),
      throwsA(isA<RecognitionException>()),
    );

    await Future<void>.delayed(Duration.zero);

    expect(client.closed, isFalse);

    client
      ..respondImmediately = true
      ..responseBody = '{"decision":"no_match","candidates":[]}';

    final recognitionApi = HttpRecognitionApi(baseUrl, client: client);

    final result = await recognitionApi.recognize(Uint8List(3));

    expect(result.decision, ApiDecision.noMatch);
    expect(client.requests, hasLength(2));
    expect(client.aborted, 1);
    expect(client.closed, isFalse);
  });
}
