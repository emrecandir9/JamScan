/// Failure categories shared by manual and live recognition.
enum RecognitionErrorKind {
  connection,
  timeout,
  rateLimited,
  unavailable,
  serverError,
  invalidImage,
  invalidResponse,
  requestRejected,
  unknown,
}

/// A recognition request could not be completed.
///
/// Unlike a no-match result, this does not represent a recognition verdict.
class RecognitionException implements Exception {
  const RecognitionException({
    required this.kind,
    required this.message,
    this.statusCode,
    this.retryAfter,
  });

  final RecognitionErrorKind kind;
  final String message;
  final int? statusCode;
  final Duration? retryAfter;

  bool get retryable => switch (kind) {
    RecognitionErrorKind.connection ||
    RecognitionErrorKind.timeout ||
    RecognitionErrorKind.rateLimited ||
    RecognitionErrorKind.unavailable ||
    RecognitionErrorKind.serverError ||
    RecognitionErrorKind.invalidResponse ||
    RecognitionErrorKind.unknown => true,
    RecognitionErrorKind.invalidImage ||
    RecognitionErrorKind.requestRejected => false,
  };

  String get userTitle => switch (kind) {
    RecognitionErrorKind.connection => 'Connection unavailable',
    RecognitionErrorKind.timeout => 'Recognition timed out',
    RecognitionErrorKind.rateLimited => 'Too many requests',
    RecognitionErrorKind.unavailable => 'Recognition service unavailable',
    RecognitionErrorKind.serverError => 'Server error',
    RecognitionErrorKind.invalidImage => 'Invalid image',
    RecognitionErrorKind.invalidResponse => 'Unexpected server response',
    RecognitionErrorKind.requestRejected => 'Request rejected',
    RecognitionErrorKind.unknown => 'Recognition failed',
  };

  String get userMessage => switch (kind) {
    RecognitionErrorKind.connection =>
      "We couldn't connect to the recognition server. "
          'Check your connection and try again.',
    RecognitionErrorKind.timeout =>
      'Recognition took too long. Please try again.',
    RecognitionErrorKind.rateLimited =>
      'The recognition service is busy. Please try again later.',
    RecognitionErrorKind.unavailable =>
      'The recognition service is temporarily unavailable.',
    RecognitionErrorKind.serverError =>
      'The recognition server encountered an error. Please try again.',
    RecognitionErrorKind.invalidImage =>
      'This image could not be processed. Please choose another photo.',
    RecognitionErrorKind.invalidResponse =>
      'The server returned an unexpected response. Please try again.',
    RecognitionErrorKind.requestRejected =>
      'The recognition request could not be accepted.',
    RecognitionErrorKind.unknown =>
      'Something went wrong during recognition. Please try again.',
  };

  @override
  String toString() => 'RecognitionException($kind): $message';
}
