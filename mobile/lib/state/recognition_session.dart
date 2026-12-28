import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/album.dart';
import '../services/recognition_api.dart';
import '../services/recognition_error.dart';
import '../services/release_details_service.dart';

/// Where a recognition request came from.
enum JobSource {
  /// Found by the server in a live camera frame (S3-03):
  /// already identified when it is added.
  live,

  /// A photo queued for POST /recognitions.
  manual,
}

/// Recognition states from the Sprint 1 review (section 4.4.3).
enum JobState {
  queued,
  processing,
  identifying,
  retrievingDetails,
  done,
  needsReview,
  failed,
}

/// Existing failure categories are preserved for UI compatibility.
///
/// Technical failures additionally carry a typed RecognitionException.
enum JobFailure { notRecognised, poorQuality, unavailable }

/// One album being recognised.
///
/// A retry represents another attempt at the same logical job.
class RecognitionJob {
  RecognitionJob._(
    this.id,
    this.source,
    Uint8List jpeg, {
    this.skipQualityCheck = false,
  }) : _jpeg = Uint8List.fromList(jpeg);

  final int id;
  final JobSource source;

  final Uint8List _jpeg;

  /// Return a copy so external modifications cannot change retry data.
  Uint8List get jpeg => Uint8List.fromList(_jpeg);

  final bool skipQualityCheck;

  JobState _state = JobState.queued;
  JobState get state => _state;

  List<ApiCandidate> _candidates = const [];
  List<ApiCandidate> get candidates => List.unmodifiable(_candidates);

  Album? _album;
  Album? get album => _album;

  JobFailure? _failure;
  JobFailure? get failure => _failure;

  RecognitionException? _error;
  RecognitionException? get error => _error;

  DateTime? _retryNotBefore;
  DateTime? get retryNotBefore => _retryNotBefore;

  int _attempt = 1;
  int get attempt => _attempt;

  Completer<RecognitionJob> _finished = Completer<RecognitionJob>();

  /// Completes when the current recognition attempt finishes.
  ///
  /// After retry() succeeds, this refers to the new attempt.
  Future<RecognitionJob> get finished => _finished.future;

  bool get isActive =>
      _state == JobState.processing ||
      _state == JobState.identifying ||
      _state == JobState.retrievingDetails;

  bool get isFinished =>
      _state == JobState.done ||
      _state == JobState.needsReview ||
      _state == JobState.failed;

  /// Only failed manual jobs with retryable technical errors can retry.
  bool get isRetryable =>
      source == JobSource.manual &&
      _state == JobState.failed &&
      _failure == JobFailure.unavailable &&
      _error?.retryable == true;

  /// Whether another attempt can begin immediately.
  bool get canRetry {
    if (!isRetryable) return false;

    final deadline = _retryNotBefore;

    return deadline == null || !DateTime.now().isBefore(deadline);
  }

  /// Human-readable feedback for the recorded failure.
  String? get failureTitle {
    if (_error != null) return _error!.userTitle;

    return switch (_failure) {
      JobFailure.notRecognised => 'Album not recognised',
      JobFailure.poorQuality => 'Unclear photo',
      JobFailure.unavailable => 'Service unavailable',
      null => null,
    };
  }
}

/// Recognition jobs of one scanning session (S2-11).
///
/// S3-08 adds:
/// - Typed technical failure propagation.
/// - Retry of the original logical job.
/// - Attempt-specific completion futures.
/// - Retry eligibility and rate-limit waiting.
/// - Guaranteed recognition-slot release.
/// - Duplicate retry prevention.
class RecognitionSession extends ChangeNotifier {
  RecognitionSession({
    required this.api,
    this.details = const BasicReleaseDetails(),
    this.maxActive = 3,
  }) : assert(maxActive > 0);

  final RecognitionApi api;
  final ReleaseDetailsService details;
  final int maxActive;

  final List<RecognitionJob> _jobs = [];

  /// Releases of live results dismissed during this session.
  final Set<String> _dismissed = {};

  /// Tracks manual requests currently occupying recognition slots.
  final Set<RecognitionJob> _running = {};

  int _nextId = 1;
  bool _disposed = false;

  List<RecognitionJob> get jobs => List.unmodifiable(_jobs);

  /// Jobs from the live camera, oldest first.
  List<RecognitionJob> get liveJobs =>
      _jobs.where((j) => j.source == JobSource.live).toList(growable: false);

  /// Manual recognition attempts currently holding a processing slot.
  int get activeCount => _running.length;

  int get queuedCount => _jobs.where((j) => j.state == JobState.queued).length;

  /// Lists an album already identified in a live camera frame.
  ///
  /// Live matches only retrieve metadata and do not occupy recognition slots.
  RecognitionJob? addLiveMatch(Uint8List jpeg, ApiCandidate release) {
    if (_disposed) return null;

    final id = release.releaseId;

    final seen =
        _dismissed.contains(id) ||
        _jobs.any(
          (j) =>
              j.source == JobSource.live &&
              j.candidates.any((c) => c.releaseId == id),
        );

    if (seen) return null;

    final job = RecognitionJob._(_nextId++, JobSource.live, jpeg)
      .._candidates = [release]
      .._state = JobState.retrievingDetails;

    _jobs.add(job);
    _notify();

    unawaited(_finishLive(job, release));

    return job;
  }

  Future<void> _finishLive(RecognitionJob job, ApiCandidate release) async {
    try {
      final album = await _albumFor(release);

      if (!_disposed) {
        job
          .._album = album
          .._state = JobState.done;
      }
    } catch (error, stackTrace) {
      _reportUnexpected(error, stackTrace);

      if (!_disposed) {
        _fail(
          job,
          JobFailure.unavailable,
          error: const RecognitionException(
            kind: RecognitionErrorKind.unknown,
            message: 'Unexpected live result failure.',
          ),
        );
      }
    } finally {
      _complete(job);
      _notify();
    }
  }

  /// Queues a manual recognition job.
  RecognitionJob addManual(Uint8List jpeg, {bool skipQualityCheck = false}) {
    if (_disposed) {
      throw StateError('The recognition session has been disposed.');
    }

    final job = RecognitionJob._(
      _nextId++,
      JobSource.manual,
      jpeg,
      skipQualityCheck: skipQualityCheck,
    );

    _jobs.add(job);
    _pump();
    _notify();

    return job;
  }

  /// Retries the same failed job, preserving its ID and original image.
  ///
  /// Returns false when:
  /// - The job does not belong to this session.
  /// - The session has been disposed.
  /// - The job is already queued or running.
  /// - The failure is not retryable.
  /// - Retry-After has not elapsed.
  bool retry(RecognitionJob job) {
    if (_disposed ||
        !_jobs.contains(job) ||
        _running.contains(job) ||
        !job.canRetry) {
      return false;
    }

    job._attempt++;

    job
      .._state = JobState.queued
      .._failure = null
      .._error = null
      .._retryNotBefore = null
      .._album = null
      .._candidates = const []
      .._finished = Completer<RecognitionJob>();

    // Put the retry behind jobs already waiting in the queue.
    _jobs.remove(job);
    _jobs.add(job);

    _pump();
    _notify();

    return true;
  }

  /// The user selected a candidate for a job that needed review.
  Future<Album> resolve(RecognitionJob job, ApiCandidate choice) async {
    if (_disposed ||
        !_jobs.contains(job) ||
        job.state != JobState.needsReview ||
        !job.candidates.contains(choice)) {
      throw StateError('This recognition candidate cannot be resolved.');
    }

    job
      .._state = JobState.retrievingDetails
      .._candidates = [choice];

    _notify();

    final album = await _albumFor(choice);

    if (!_disposed) {
      job
        .._album = album
        .._state = JobState.done;

      _notify();
    }

    return album;
  }

  /// Removes a completed or queued job.
  ///
  /// Active recognition attempts cannot be dismissed.
  void dismiss(RecognitionJob job) {
    if (_disposed ||
        !_jobs.contains(job) ||
        job.isActive ||
        _running.contains(job)) {
      return;
    }

    if (job.source == JobSource.live) {
      _dismissed.addAll(job.candidates.map((c) => c.releaseId));
    }

    if (job.state == JobState.queued) {
      _fail(
        job,
        JobFailure.unavailable,
        error: const RecognitionException(
          kind: RecognitionErrorKind.requestRejected,
          message: 'Recognition job dismissed.',
        ),
      );

      _complete(job);
    }

    _jobs.remove(job);
    _notify();
  }

  /// Ends the session's completed-job history.
  ///
  /// Running and queued jobs remain available.
  void clearFinished() {
    if (_disposed) return;

    _dismissed.clear();

    _jobs.removeWhere(
      (job) =>
          !job.isActive &&
          !_running.contains(job) &&
          job.state != JobState.queued,
    );

    _notify();
  }

  /// Starts queued attempts while a recognition slot is available.
  void _pump() {
    while (!_disposed && activeCount < maxActive) {
      final next = _firstQueued();

      if (next == null) return;

      next._state = JobState.processing;

      // Reserve the slot before beginning any asynchronous work.
      _running.add(next);

      unawaited(_run(next));
    }
  }

  RecognitionJob? _firstQueued() {
    for (final job in _jobs) {
      if (job.source == JobSource.manual &&
          job.state == JobState.queued &&
          !_running.contains(job)) {
        return job;
      }
    }

    return null;
  }

  Future<void> _run(RecognitionJob job) async {
    try {
      _notify();

      // Yield once so the processing state remains observable.
      await Future<void>.delayed(Duration.zero);

      if (_disposed) return;

      job._state = JobState.identifying;
      _notify();

      final result = await api.recognize(
        job.jpeg,
        skipQualityCheck: job.skipQualityCheck,
      );

      if (_disposed) return;

      // A malformed match must not cause an uncaught RangeError.
      if ((result.decision == ApiDecision.match ||
              result.decision == ApiDecision.needsReview) &&
          result.candidates.isEmpty) {
        throw const RecognitionException(
          kind: RecognitionErrorKind.invalidResponse,
          message: 'Recognition returned no candidates for its decision.',
        );
      }

      job._candidates = List.of(result.candidates);

      switch (result.decision) {
        case ApiDecision.match:
          job._state = JobState.retrievingDetails;
          _notify();

          final album = await _albumFor(result.candidates.first);

          if (_disposed) return;

          job
            .._album = album
            .._state = JobState.done;

        case ApiDecision.needsReview:
          job._state = JobState.needsReview;

        case ApiDecision.noMatch:
          _fail(job, JobFailure.notRecognised);

        case ApiDecision.poorQuality:
          _fail(job, JobFailure.poorQuality);
      }
    } on RecognitionException catch (error) {
      if (!_disposed) {
        _fail(job, JobFailure.unavailable, error: error);
      }
    } on Exception catch (error, stackTrace) {
      if (!_disposed) {
        _fail(
          job,
          JobFailure.unavailable,
          error: const RecognitionException(
            kind: RecognitionErrorKind.unknown,
            message: 'Unexpected recognition service failure.',
          ),
        );
      }

      _reportUnexpected(error, stackTrace);
    } catch (error, stackTrace) {
      // Protect the queue from unexpected implementation errors too.
      if (!_disposed) {
        _fail(
          job,
          JobFailure.unavailable,
          error: const RecognitionException(
            kind: RecognitionErrorKind.unknown,
            message: 'Unexpected recognition processing failure.',
          ),
        );
      }

      _reportUnexpected(error, stackTrace);
    } finally {
      // Release the slot on success, failure and disposal.
      _running.remove(job);

      _complete(job);

      if (!_disposed) {
        // Start another queued job before notifying observers.
        _pump();
        _notify();
      }
    }
  }

  Future<Album> _albumFor(ApiCandidate release) async {
    try {
      return await details.details(release);
    } on Exception {
      // Album identification remains valid even when metadata fails.
      return albumFromCandidate(release);
    }
  }

  void _fail(
    RecognitionJob job,
    JobFailure failure, {
    RecognitionException? error,
  }) {
    job
      .._state = JobState.failed
      .._failure = failure
      .._error = error
      .._album = null
      .._candidates = const []
      .._retryNotBefore = null;

    if (error?.retryable == true) {
      final delay =
          error!.retryAfter ??
          (error.kind == RecognitionErrorKind.rateLimited
              ? const Duration(seconds: 5)
              : Duration.zero);

      if (delay > Duration.zero) {
        job._retryNotBefore = DateTime.now().add(delay);
      }
    }
  }

  void _complete(RecognitionJob job) {
    if (!job._finished.isCompleted) {
      job._finished.complete(job);
    }
  }

  /// Logs unexpected failures without parsing or filtering the stack trace.
  ///
  /// Diagnostic logging must not interrupt recognition failure handling.
  void _reportUnexpected(Object error, StackTrace stackTrace) {
    debugPrint('Unexpected recognition error: $error');
    debugPrint(stackTrace.toString());
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;

    for (final job in _jobs) {
      if (!job.isFinished) {
        _fail(
          job,
          JobFailure.unavailable,
          error: const RecognitionException(
            kind: RecognitionErrorKind.requestRejected,
            message: 'Recognition session closed.',
          ),
        );
      }

      _complete(job);
    }

    _running.clear();

    super.dispose();
  }
}
