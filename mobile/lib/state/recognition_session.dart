import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/album.dart';
import '../services/recognition_api.dart';
import '../services/release_details_service.dart';

/// Where a recognition request came from.
enum JobSource {
  /// Found by the server in a live camera frame (S3-03): already
  /// identified when it is added.
  live,

  /// A photo the user took or imported; sent to `POST /recognitions`.
  manual,
}

/// Recognition states from the Sprint 1 review (section 4.4.3). Live
/// matches arrive identified and only pass through [retrievingDetails].
enum JobState {
  /// Waiting for a free recognition slot.
  queued,

  /// Taking a slot; the image is being prepared for upload.
  processing,

  /// The backend is searching for the album.
  identifying,

  /// Identified; album details are being fetched.
  retrievingDetails,

  /// Recognised: [RecognitionJob.album] is set.
  done,

  /// Several plausible albums: the user picks from
  /// [RecognitionJob.candidates].
  needsReview,

  /// Not identified: see [RecognitionJob.failure].
  failed,
}

enum JobFailure { notRecognised, poorQuality, unavailable }

/// One album being recognised.
class RecognitionJob {
  RecognitionJob._(
    this.id,
    this.source,
    this.jpeg, {
    this.skipQualityCheck = false,
  });

  final int id;
  final JobSource source;

  /// The cover crop sent for recognition (for a live match, cut out of
  /// the frame); also shown as the card image.
  final Uint8List jpeg;
  final bool skipQualityCheck;

  JobState _state = JobState.queued;
  JobState get state => _state;

  List<ApiCandidate> _candidates = const [];
  List<ApiCandidate> get candidates => _candidates;

  Album? _album;
  Album? get album => _album;

  JobFailure? _failure;
  JobFailure? get failure => _failure;

  final _finished = Completer<RecognitionJob>();

  /// Completes when the job is done, needs review or failed.
  Future<RecognitionJob> get finished => _finished.future;

  /// Holds one of the recognition slots.
  bool get isActive =>
      _state == JobState.processing ||
      _state == JobState.identifying ||
      _state == JobState.retrievingDetails;

  bool get isFinished =>
      _state == JobState.done ||
      _state == JobState.needsReview ||
      _state == JobState.failed;
}

/// The recognition jobs of one scanning session (S2-11).
///
/// - At most [maxActive] photos are recognised at once (FR-06); the rest
///   wait in a queue (FR-07). Live matches are already identified, so they
///   take no slot while their details load.
/// - A live match keeps going after its cover leaves the camera view
///   (FR-08): it only needs the crop cut out of the sent frame.
/// - Finished jobs free their slot but stay listed until dismissed or the
///   app closes (FR-09, FR-10).
/// - A live album is listed once per session, and not again after the
///   user dismissed it.
class RecognitionSession extends ChangeNotifier {
  RecognitionSession({
    required this.api,
    this.details = const BasicReleaseDetails(),
    this.maxActive = 3,
  });

  final RecognitionApi api;
  final ReleaseDetailsService details;
  final int maxActive;

  final List<RecognitionJob> _jobs = [];

  /// Releases of live results the user dismissed this session.
  final Set<String> _dismissed = {};
  int _nextId = 1;
  bool _disposed = false;

  List<RecognitionJob> get jobs => List.unmodifiable(_jobs);

  /// Jobs from the live camera, oldest first, for the scan page.
  List<RecognitionJob> get liveJobs =>
      _jobs.where((j) => j.source == JobSource.live).toList(growable: false);

  /// Photos holding a recognition slot.
  int get activeCount =>
      _jobs.where((j) => j.source == JobSource.manual && j.isActive).length;

  /// Lists an album the server found in a live frame, with [jpeg] (the
  /// cover cut out of that frame) as its card image. Returns `null` when
  /// the album is already listed or was dismissed this session.
  RecognitionJob? addLiveMatch(Uint8List jpeg, ApiCandidate release) {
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
    job
      .._album = await _albumFor(release)
      .._state = JobState.done;
    job._finished.complete(job);
    _notify();
  }

  /// Queues a photo the user took or imported, ahead of live requests.
  RecognitionJob addManual(Uint8List jpeg, {bool skipQualityCheck = false}) {
    return _add(
      RecognitionJob._(
        _nextId++,
        JobSource.manual,
        jpeg,
        skipQualityCheck: skipQualityCheck,
      ),
    );
  }

  RecognitionJob _add(RecognitionJob job) {
    _jobs.add(job);
    _notify();
    _pump();
    return job;
  }

  /// The user picked [choice] for a job that needed review.
  Future<Album> resolve(RecognitionJob job, ApiCandidate choice) async {
    job
      .._state = JobState.retrievingDetails
      .._candidates = [choice];
    _notify();
    job
      .._album = await _albumFor(choice)
      .._state = JobState.done;
    _notify();
    return job._album!;
  }

  /// Removes a finished job. A dismissed live album is not listed again
  /// while the camera keeps seeing it.
  void dismiss(RecognitionJob job) {
    if (job.isActive) return;
    if (job.source == JobSource.live) {
      _dismissed.addAll(job.candidates.map((c) => c.releaseId));
    }
    _jobs.remove(job);
    _notify();
  }

  /// Ends the session: forgets every job that is not running.
  void clearFinished() {
    _dismissed.clear();
    _jobs.removeWhere((j) => !j.isActive && j.state != JobState.queued);
    _notify();
  }

  void _pump() {
    while (!_disposed && activeCount < maxActive) {
      final next = _firstQueued();
      if (next == null) return;
      next._state = JobState.processing;
      unawaited(_run(next));
    }
  }

  RecognitionJob? _firstQueued() {
    for (final job in _jobs) {
      if (job.state == JobState.queued) return job;
    }
    return null;
  }

  Future<void> _run(RecognitionJob job) async {
    _notify();
    // The crop is already flattened and encoded; this step yields once so
    // the state is visible before the upload starts.
    await Future<void>.delayed(Duration.zero);
    job._state = JobState.identifying;
    _notify();
    try {
      final result = await api.recognize(
        job.jpeg,
        skipQualityCheck: job.skipQualityCheck,
      );
      job._candidates = result.candidates;
      switch (result.decision) {
        case ApiDecision.match:
          job._state = JobState.retrievingDetails;
          _notify();
          job._album = await _albumFor(result.candidates.first);
          job._state = JobState.done;
        case ApiDecision.needsReview:
          job._state = JobState.needsReview;
        case ApiDecision.noMatch:
          _fail(job, JobFailure.notRecognised);
        case ApiDecision.poorQuality:
          _fail(job, JobFailure.poorQuality);
      }
    } on Exception {
      // Network errors, timeouts and server errors all mean "try again".
      _fail(job, JobFailure.unavailable);
    }
    job._finished.complete(job);
    _notify();
    _pump();
  }

  Future<Album> _albumFor(ApiCandidate release) async {
    try {
      return await details.details(release);
    } on Exception {
      // Details are a bonus: the album is identified even if they fail.
      return albumFromCandidate(release);
    }
  }

  void _fail(RecognitionJob job, JobFailure failure) {
    job
      .._state = JobState.failed
      .._failure = failure;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
