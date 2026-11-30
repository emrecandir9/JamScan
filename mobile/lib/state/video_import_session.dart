import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import '../models/album.dart';
import '../services/frame_scan_api.dart';
import '../services/recognition_api.dart';
import '../services/release_details_service.dart';
import '../services/video_frames.dart';
import '../vision/cover_crop.dart';
import '../vision/geometry.dart';
import '../vision/record_tally.dart';
import '../vision/video_sampler.dart';

/// Cuts the cover inside normalised [corners] out of a frame.
typedef CoverCropper = Future<Uint8List?> Function(
  Uint8List jpeg,
  List<Point2> corners,
);

enum VideoImportPhase { idle, tooLong, unreadable, running, unavailable, done }

enum ProblemKind {
  /// No sharp frame in this stretch.
  blurry,

  /// The frames here could not be checked (the request failed twice).
  skipped,
}

class ImportProblem {
  const ImportProblem(this.kind, this.start, this.end);

  final ProblemKind kind;
  final Duration start;
  final Duration end;
}

/// The frame kept for one 500 ms window of the video.
class SeenFrame {
  const SeenFrame(this.index, this.at, this.jpeg);

  final int index;
  final Duration at;

  /// Null when the window was blurry.
  final Uint8List? jpeg;

  bool get blurry => jpeg == null;
}

/// A record found in the video, or added by hand on the result screen.
class FoundRecord {
  FoundRecord._(this.releaseId, this.album, {required this.fromVideo});

  final String releaseId;

  /// The scan's title, artist and year at first; full details once loaded.
  Album album;

  /// The cover cut out of the frame where it was seen best. Null for
  /// records added by hand, and until it is ready.
  Uint8List? crop;
  final bool fromVideo;
  int? _cropFrame;
}

/// Runs one shelf video through frame recognition (video import): keeps
/// the sharpest frame of every window, sends those to `POST /scans` with
/// [maxInFlight] requests at a time, and lists every record found once.
class VideoImportSession extends ChangeNotifier {
  VideoImportSession({
    required VideoFrameSource frames,
    required this.api,
    required this.details,
    this.wake,
    VideoSampler? sampler,
    this.maxLength = const Duration(minutes: 2),
    this.maxInFlight = 2,
    CoverCropper? cropper,
  }) : _source = frames,
       sampler = sampler ?? VideoSampler(frames),
       _cropper = cropper ?? _cropInIsolate;

  final VideoFrameSource _source;
  final FrameScanApi api;
  final ReleaseDetailsService details;
  final ScreenWake? wake;
  final VideoSampler sampler;
  final Duration maxLength;
  final int maxInFlight;
  final CoverCropper _cropper;

  /// The first answers that must all fail before the service counts as
  /// unreachable.
  static const _failuresBeforeUnavailable = 3;

  final RecordTally _tally = RecordTally();
  final List<FoundRecord> _records = [];
  final List<SeenFrame> _frames = [];
  final List<SampleWindow> _windows = [];
  final Set<int> _skipped = {};
  final Queue<(int, SampledFrame)> _queue = Queue();
  final List<Future<void>> _crops = [];

  VideoImportPhase _phase = VideoImportPhase.idle;
  int _totalWindows = 0;
  int _finishedWindows = 0;
  int _inFlight = 0;
  int _earlyFailures = 0;
  bool _anySucceeded = false;
  bool _stopped = false;
  bool _disposed = false;
  Completer<void>? _drained;

  VideoImportPhase get phase => _phase;

  /// Share of the video's windows answered or found blurry, 0 to 1.
  double get progress =>
      _totalWindows == 0 ? 0 : (_finishedWindows / _totalWindows).clamp(0, 1);

  List<FoundRecord> get records => List.unmodifiable(_records);
  List<SeenFrame> get frames => List.unmodifiable(_frames);

  /// Blurry and skipped stretches, by start time.
  List<ImportProblem> get problems {
    final window = sampler.window;
    final list = [
      for (final s in blurryStretches(_windows, window))
        ImportProblem(ProblemKind.blurry, s.start, s.end),
      ..._skippedStretches(window),
    ]..sort((a, b) => a.start.compareTo(b.start));
    return list;
  }

  /// Confirmed covers in the frame at [frameIndex], for "what we saw".
  List<ScanCover> coversIn(int frameIndex) => _tally.coversIn(frameIndex);

  /// Runs the import. Completes once it has stopped for any reason.
  Future<void> start(String path) async {
    if (_phase != VideoImportPhase.idle) return;
    final length = await _source.duration(path);
    if (length == null) return _setPhase(VideoImportPhase.unreadable);
    if (length > maxLength) return _setPhase(VideoImportPhase.tooLong);

    final window = sampler.window;
    _totalWindows = (length.inMicroseconds / window.inMicroseconds)
        .ceil()
        .clamp(1, 1 << 20);
    _setPhase(VideoImportPhase.running);
    await wake?.keepAwake(true);
    try {
      await for (final w in sampler.sample(path, length)) {
        if (_stopped) break;
        final index = _frames.length;
        _windows.add(w);
        _frames.add(SeenFrame(index, w.frame?.at ?? w.start, w.frame?.jpeg));
        final frame = w.frame;
        if (frame == null) {
          _finishedWindows++;
          _notify();
        } else {
          _queue.add((index, frame));
          _pump();
        }
      }
      await _drain();
      if (_phase == VideoImportPhase.running) {
        await Future.wait(_crops);
        await _refreshCrops();
        _setPhase(VideoImportPhase.done);
      }
    } finally {
      _stopped = true;
      await wake?.keepAwake(false);
    }
  }

  /// Stops the import and keeps what was found so far.
  void cancel() {
    if (_phase != VideoImportPhase.running) return;
    _stopped = true;
    _queue.clear();
    _setPhase(VideoImportPhase.done);
    _checkDrained();
  }

  /// Lists an album found by hand (Scan it, Search, a tap on a frame).
  /// Returns false when that album is already listed.
  bool addExtra(Album album) {
    if (_records.any((r) => r.releaseId == album.id)) return false;
    _records.add(FoundRecord._(album.id, album, fromVideo: false));
    _notify();
    return true;
  }

  void _pump() {
    while (!_stopped && _inFlight < maxInFlight && _queue.isNotEmpty) {
      final (index, frame) = _queue.removeFirst();
      _inFlight++;
      unawaited(_send(index, frame));
    }
  }

  Future<void> _send(int index, SampledFrame frame) async {
    List<ScanCover>? covers;
    for (var attempt = 0; attempt < 2 && covers == null; attempt++) {
      if (_stopped) break;
      try {
        covers = await api.scan(frame.jpeg);
      } on Exception {
        covers = null;
      }
    }
    _inFlight--;
    if (!_stopped) {
      _finishedWindows++;
      if (covers == null) {
        _skipped.add(index);
        if (!_anySucceeded && ++_earlyFailures >= _failuresBeforeUnavailable) {
          _stopped = true;
          _queue.clear();
          _setPhase(VideoImportPhase.unavailable);
        }
      } else {
        _anySucceeded = true;
        for (final release in _tally.add(index, covers)) {
          _confirm(release);
        }
      }
      _notify();
      _pump();
    }
    _checkDrained();
  }

  void _confirm(ApiCandidate release) {
    if (_records.any((r) => r.releaseId == release.releaseId)) return;
    final record = FoundRecord._(
      release.releaseId,
      albumFromCandidate(release),
      fromVideo: true,
    );
    _records.add(record);
    _crops.add(_cropFor(record));
    unawaited(_loadDetails(record, release));
  }

  Future<void> _loadDetails(FoundRecord record, ApiCandidate release) async {
    try {
      record.album = await details.details(release);
      _notify();
    } on Exception {
      // Details are a bonus: the scan's title and artist stay.
    }
  }

  Future<void> _cropFor(FoundRecord record) async {
    final best = _tally.best(record.releaseId);
    final jpeg = best == null ? null : _frames[best.frame].jpeg;
    if (best == null || jpeg == null) return;
    record._cropFrame = best.frame;
    final corners = best.corners;
    record.crop = await _cropper(jpeg, corners);
    _notify();
  }

  /// Re-cuts covers that were later seen better in another frame.
  Future<void> _refreshCrops() async {
    await Future.wait([
      for (final record in _records)
        if (record.fromVideo &&
            _tally.best(record.releaseId)?.frame != record._cropFrame)
          _cropFor(record),
    ]);
  }

  Future<void> _drain() {
    _drained = Completer<void>();
    _checkDrained();
    return _drained!.future;
  }

  void _checkDrained() {
    final drained = _drained;
    if (drained == null || drained.isCompleted) return;
    if (_inFlight == 0 && (_queue.isEmpty || _stopped)) drained.complete();
  }

  List<ImportProblem> _skippedStretches(Duration window) {
    final indices = _skipped.toList()..sort();
    final out = <ImportProblem>[];
    for (final i in indices) {
      final start = _windows[i].start;
      final end = start + window;
      if (out.isNotEmpty && out.last.end == start) {
        out[out.length - 1] = ImportProblem(
          ProblemKind.skipped,
          out.last.start,
          end,
        );
      } else {
        out.add(ImportProblem(ProblemKind.skipped, start, end));
      }
    }
    return out;
  }

  void _setPhase(VideoImportPhase phase) {
    _phase = phase;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopped = true;
    _queue.clear();
    super.dispose();
  }
}

Future<Uint8List?> _cropInIsolate(Uint8List jpeg, List<Point2> corners) =>
    Isolate.run(() => _cropCover(jpeg, corners));

/// The cover inside [corners] of [jpeg], flattened and encoded. Null when
/// the frame cannot be decoded or the corners span no area.
Uint8List? _cropCover(Uint8List jpeg, List<Point2> corners) {
  final image = _decode(jpeg);
  if (image == null) return null;
  final crop = flattenCorners(ImageSource(image), corners, side: 256);
  return crop == null ? null : encodeCrop(crop);
}

img.Image? _decode(Uint8List jpeg) {
  try {
    return img.decodeJpg(jpeg);
  } on img.ImageException {
    return null;
  }
}
