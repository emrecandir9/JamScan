import 'recognition_error.dart';

/// Controls failure feedback and retry timing for live recognition.
///
/// A failed frame is never resubmitted automatically. Once the retry
/// interval has elapsed, the next suitable camera frame may be uploaded.
class LiveRecognitionRecovery {
  LiveRecognitionRecovery({
    this.retryDelay = const Duration(seconds: 2),
    this.rateLimitDelay = const Duration(seconds: 5),
    this.nonRetryableDelay = const Duration(seconds: 5),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration retryDelay;
  final Duration rateLimitDelay;
  final Duration nonRetryableDelay;
  final DateTime Function() _clock;

  RecognitionException? _error;
  DateTime? _retryNotBefore;

  RecognitionException? get error => _error;

  DateTime? get retryNotBefore => _retryNotBefore;

  bool get unavailable => _error != null;

  bool get canUpload {
    final deadline = _retryNotBefore;

    return deadline == null || !_clock().isBefore(deadline);
  }

  /// Records a failed frame request.
  void recordFailure(RecognitionException error) {
    _error = error;

    final fallback = switch (error.kind) {
      RecognitionErrorKind.rateLimited => rateLimitDelay,
      RecognitionErrorKind.invalidImage ||
      RecognitionErrorKind.requestRejected => nonRetryableDelay,
      _ => retryDelay,
    };

    final requestedDelay = error.retryAfter ?? fallback;

    final delay = requestedDelay.isNegative ? Duration.zero : requestedDelay;

    _retryNotBefore = _clock().add(delay);
  }

  /// Clears failure feedback after any successful server response,
  /// including a successful response with no matching albums.
  void recordSuccess() {
    _error = null;
    _retryNotBefore = null;
  }

  /// Clears the recovery state when ending a camera session.
  void reset() {
    recordSuccess();
  }
}
