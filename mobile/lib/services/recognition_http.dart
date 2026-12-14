import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'recognition_api.dart';
import 'recognition_error.dart';

/// Shared HTTP transport for recognition endpoints.
///
/// Supports structured S3-08 backend errors while remaining compatible
/// with older backends that return plain error messages.
class RecognitionHttp {
  const RecognitionHttp._();

  /// Sends a recognition request with an end-to-end timeout.
  ///
  /// When an abort trigger is supplied, a timed-out request is also
  /// cancelled at the HTTP transport level.
  static Future<http.Response> send({
    required http.Client client,
    required http.BaseRequest request,
    required Duration timeout,
    Completer<void>? abort,
  }) async {
    final http.Response response;

    try {
      response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(
            timeout,
            onTimeout: () {
              if (abort != null && !abort.isCompleted) {
                abort.complete();
              }

              throw TimeoutException('Recognition request timed out.', timeout);
            },
          );
    } on TimeoutException {
      throw const RecognitionUnavailableException(
        'Recognition request timed out.',
        kind: RecognitionErrorKind.timeout,
      );
    } on SocketException catch (error) {
      throw RecognitionUnavailableException(
        error.message,
        kind: RecognitionErrorKind.connection,
      );
    } on http.ClientException catch (error) {
      throw RecognitionUnavailableException(
        error.message,
        kind: RecognitionErrorKind.connection,
      );
    } on IOException catch (error) {
      throw RecognitionUnavailableException(
        error.toString(),
        kind: RecognitionErrorKind.connection,
      );
    }

    if (response.statusCode != 200) {
      throw classifyResponse(response);
    }

    return response;
  }

  /// Classifies structured backend errors, with HTTP status as a fallback.
  static RecognitionUnavailableException classifyResponse(
    http.Response response,
  ) {
    final status = response.statusCode;

    final fallbackKind = switch (status) {
      413 || 415 || 422 => RecognitionErrorKind.invalidImage,
      408 => RecognitionErrorKind.timeout,
      429 => RecognitionErrorKind.rateLimited,
      502 || 503 || 504 => RecognitionErrorKind.unavailable,
      >= 500 && <= 599 => RecognitionErrorKind.serverError,
      >= 400 && <= 499 => RecognitionErrorKind.requestRejected,
      _ => RecognitionErrorKind.invalidResponse,
    };

    final detail = _readStructuredError(response.body);

    final kind = switch (detail?['code']) {
      'invalid_request' when status == 422 =>
        RecognitionErrorKind.requestRejected,
      'invalid_image' when status == 422 => RecognitionErrorKind.invalidImage,
      'image_too_large' when status == 413 => RecognitionErrorKind.invalidImage,
      'recognition_unavailable' when status == 503 =>
        RecognitionErrorKind.unavailable,
      'rate_limited' when status == 429 => RecognitionErrorKind.rateLimited,
      'recognition_failed' when status == 500 =>
        RecognitionErrorKind.serverError,
      _ => fallbackKind,
    };

    final serverMessage = detail?['message'];

    return RecognitionUnavailableException(
      serverMessage is String && serverMessage.isNotEmpty
          ? serverMessage
          : 'HTTP $status',
      kind: kind,
      statusCode: status,
      retryAfter: parseRetryAfter(response.headers['retry-after']),
    );
  }

  /// Reads the structured error detail without assuming all servers
  /// return JSON or use the latest recognition error contract.
  static Map<String, Object?>? _readStructuredError(String body) {
    try {
      final decoded = jsonDecode(body);

      if (decoded is Map<String, Object?>) {
        final detail = decoded['detail'];

        if (detail is Map<String, Object?>) {
          return detail;
        }
      }
    } on FormatException {
      return null;
    }

    return null;
  }

  /// Supports both standard Retry-After formats: seconds and HTTP dates.
  static Duration? parseRetryAfter(String? value) {
    if (value == null || value.trim().isEmpty) {
      return null;
    }

    final seconds = int.tryParse(value.trim());

    if (seconds != null) {
      return seconds < 0 ? null : Duration(seconds: seconds);
    }

    try {
      final deadline = HttpDate.parse(value.trim());
      final delay = deadline.difference(DateTime.now().toUtc());

      return delay.isNegative ? Duration.zero : delay;
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }

  /// Creates a failure for an invalid successful-response body.
  static RecognitionUnavailableException invalidResponse(String message) {
    return RecognitionUnavailableException(
      message,
      kind: RecognitionErrorKind.invalidResponse,
      statusCode: 200,
    );
  }
}
