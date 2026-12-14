import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'recognition_api.dart';
import 'recognition_error.dart';

/// Shared HTTP transport for recognition endpoints.
///
/// Keeps transport failures separate from valid recognition responses
/// and ensures consistent error categories across recognition clients.
class RecognitionHttp {
  const RecognitionHttp._();

  /// Sends a recognition request with a timeout covering both the
  /// request and the reception of its complete response body.
  static Future<http.Response> send({
    required http.Client client,
    required http.BaseRequest request,
    required Duration timeout,
  }) async {
    final http.Response response;

    try {
      response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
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

  /// Converts unsuccessful HTTP responses into recognition failures.
  static RecognitionUnavailableException classifyResponse(
    http.Response response,
  ) {
    final status = response.statusCode;

    final kind = switch (status) {
      413 || 415 || 422 => RecognitionErrorKind.invalidImage,
      408 => RecognitionErrorKind.timeout,
      429 => RecognitionErrorKind.rateLimited,
      502 || 503 || 504 => RecognitionErrorKind.unavailable,
      >= 500 && <= 599 => RecognitionErrorKind.serverError,
      >= 400 && <= 499 => RecognitionErrorKind.requestRejected,
      _ => RecognitionErrorKind.invalidResponse,
    };

    return RecognitionUnavailableException(
      'HTTP $status',
      kind: kind,
      statusCode: status,
      retryAfter: parseRetryAfter(response.headers['retry-after']),
    );
  }

  /// Supports both standard Retry-After formats:
  /// - Number of seconds.
  /// - An HTTP date.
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

  /// Used when an HTTP request succeeds but its response cannot be parsed.
  static RecognitionUnavailableException invalidResponse(String message) {
    return RecognitionUnavailableException(
      message,
      kind: RecognitionErrorKind.invalidResponse,
      statusCode: 200,
    );
  }
}
