import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../vision/camera_frame.dart';
import '../vision/frame_scanner.dart';
import 'frame_scan_api.dart';
import 'live_recognition_recovery.dart';
import 'live_scanner.dart';
import 'recognition_error.dart';

/// The passthrough camera [QuestCameraChannel.open] started.
class QuestCameraInfo {
  const QuestCameraInfo({
    required this.textureId,
    required this.width,
    required this.height,
  });

  final int textureId;
  final int width;
  final int height;
}

/// Calls into the native Meta Quest camera
/// (`android/app/src/main/kotlin/.../QuestCamera.kt`).
class QuestCameraChannel {
  const QuestCameraChannel();

  static const _methods = MethodChannel('jamscan/quest_camera');
  static const _frames = EventChannel('jamscan/quest_camera/frames');

  /// Whether the app runs on a Meta Quest headset. False on phones and on
  /// platforms without the native side (iOS, tests).
  Future<bool> isQuest() async {
    try {
      return await _methods.invokeMethod<bool>('isQuest') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Asks for the headset camera permissions. Returns `granted`, `denied`
  /// or `permanentlyDenied`.
  Future<String> requestPermission() async =>
      await _methods.invokeMethod<String>('requestPermission') ?? 'denied';

  /// Opens the camera. Throws a [PlatformException] with code
  /// `accessDenied` or `unavailable` when it cannot.
  Future<QuestCameraInfo> open({required Duration frameInterval}) async {
    final info = await _methods.invokeMapMethod<String, Object?>('open', {
      'frameIntervalMs': frameInterval.inMilliseconds,
    });
    return QuestCameraInfo(
      textureId: info!['textureId']! as int,
      width: info['width']! as int,
      height: info['height']! as int,
    );
  }

  Future<void> close() => _methods.invokeMethod<void>('close');

  /// Saves the next camera frame as a JPEG and returns its path.
  Future<String?> takePicture() => _methods.invokeMethod<String>('takePicture');

  /// YUV frames while the camera is open, at most one per frame interval.
  Stream<CameraFrame> frames() =>
      _frames.receiveBroadcastStream().map((event) => questFrame(event as Map));
}

/// Builds a [CameraFrame] from a native frame message. The passthrough
/// image is already upright, so it needs no rotation.
CameraFrame questFrame(Map<Object?, Object?> data) => CameraFrame(
  width: data['width']! as int,
  height: data['height']! as int,
  y: data['y']! as Uint8List,
  yRowStride: data['yRowStride']! as int,
  u: data['u']! as Uint8List,
  v: data['v']! as Uint8List,
  uvRowStride: data['uvRowStride']! as int,
  uvPixelStride: data['uvPixelStride']! as int,
);

/// [LiveScanner] for the Meta Quest passthrough camera, shown in a Flutter
/// texture. Recognition works as in [CameraLiveScanner]: frames go to the
/// same background [FrameScanner], frames that arrive while it is busy are
/// dropped, and at most one frame is with [api] at a time.
class QuestLiveScanner extends LiveScanner {
  QuestLiveScanner({
    required this.api,
    this.channel = const QuestCameraChannel(),
    this.frameInterval = const Duration(milliseconds: 200),
    this.retryDelay = const Duration(seconds: 2),
  });

  final FrameScanApi api;
  final QuestCameraChannel channel;
  final Duration frameInterval;

  /// Wait after a failed request before sending another frame.
  final Duration retryDelay;

  LiveScannerState _state = LiveScannerState.idle;
  QuestCameraInfo? _camera;
  StreamSubscription<CameraFrame>? _frames;
  FrameAnalysisWorker? _worker;
  List<CoverSnapshot> _covers = const [];
  final _matches = StreamController<LiveMatch>.broadcast();
  bool _busy = false;
  bool _uploading = false;
  late final _recovery = LiveRecognitionRecovery(retryDelay: retryDelay);

  /// Changes when the camera closes or analysis pauses, so late answers from
  /// before that are ignored.
  int _generation = 0;
  bool _paused = false;
  int _frameCount = 0;
  int _totalMs = 0;

  // Start and stop requests only set [_wanted]; [_settle] opens or closes
  // the camera until it matches, like CameraLiveScanner.
  bool _wanted = false;
  bool _refused = false;
  bool _disposed = false;
  Future<void>? _transition;

  @override
  LiveScannerState get state => _state;
  @override
  CameraController? get controller => null;
  @override
  int? get textureId => _camera?.textureId;
  @override
  List<CoverSnapshot> get covers => _covers;
  @override
  Stream<LiveMatch> get matches => _matches.stream;
  @override
  bool get serviceUnavailable => _recovery.unavailable;
  @override
  RecognitionException? get recognitionError => _recovery.error;
  @override
  int get sensorDegrees => 0;
  @override
  double get previewAspect {
    final camera = _camera;
    return camera == null ? 4 / 3 : camera.width / camera.height;
  }

  @override
  double get averageAnalysisMs => _frameCount == 0 ? 0 : _totalMs / _frameCount;
  @override
  int get analysedFrames => _frameCount;

  @override
  bool get analysisPaused => _paused;
  @override
  set analysisPaused(bool value) {
    if (_paused == value) return;
    _paused = value;
    _generation++;
    if (value) {
      // Stop the native side copying frames nobody analyses.
      _frames?.cancel();
      _frames = null;
      _covers = const [];
      _worker?.reset();
      notifyListeners();
    } else if (_camera != null) {
      _listen();
    }
  }

  @override
  Future<void> start() {
    _wanted = true;
    return _reconcile();
  }

  @override
  Future<void> stop() {
    _wanted = false;
    return _reconcile();
  }

  @override
  Future<void> requestAccess() {
    _refused = false;
    return start();
  }

  Future<void> _reconcile() =>
      _transition ??= _settle().whenComplete(() => _transition = null);

  Future<void> _settle() async {
    while (true) {
      if (_wanted && _camera == null && !_refused) {
        if (!await _open()) return;
      } else if (!_wanted && _camera != null) {
        await _close();
      } else {
        return;
      }
    }
  }

  Future<bool> _open() async {
    _setState(LiveScannerState.starting);
    try {
      final permission = await channel.requestPermission();
      if (permission != 'granted') {
        _refused = true;
        _setState(
          permission == 'permanentlyDenied'
              ? LiveScannerState.permissionPermanentlyDenied
              : LiveScannerState.permissionDenied,
        );
        return false;
      }
      _worker ??= await FrameAnalysisWorker.spawn();
      if (_disposed) {
        _worker?.close();
        _worker = null;
        return true;
      }
      if (!_wanted) {
        _setState(LiveScannerState.idle);
        return true;
      }
      final camera = await channel.open(frameInterval: frameInterval);
      if (_disposed) {
        await channel.close();
        return true;
      }
      _camera = camera;
      if (!_paused) _listen();
      _setState(LiveScannerState.running);
      return true;
    } on PlatformException catch (error) {
      debugPrint('Quest camera unavailable: ${error.code} ${error.message}');
      _camera = null;
      if (_disposed || !_wanted) {
        // Stopped while opening: not an error worth showing.
        _setState(LiveScannerState.idle);
        return true;
      }
      final denied = error.code == 'accessDenied';
      _refused = denied;
      _setState(
        denied
            ? LiveScannerState.permissionDenied
            : LiveScannerState.unavailable,
      );
      return false;
    }
  }

  Future<void> _close() async {
    _generation++;
    await _frames?.cancel();
    _frames = null;
    _camera = null;
    try {
      await channel.close();
    } on PlatformException {
      // Already closed.
    }
    _covers = const [];
    _recovery.reset();
    _worker?.reset();
    _setState(LiveScannerState.idle);
  }

  void _listen() {
    _frames = channel.frames().listen(_onFrame, onError: _onCameraLost);
  }

  /// The native camera closed itself (disconnected or failed) after it was
  /// opened. The next [start], for example when the app resumes, reopens it.
  void _onCameraLost(Object error) {
    debugPrint('Quest camera lost: $error');
    _generation++;
    _frames?.cancel();
    _frames = null;
    _camera = null;
    _covers = const [];
    _worker?.reset();
    _setState(LiveScannerState.unavailable);
  }

  void _onFrame(CameraFrame frame) {
    if (_busy || _paused || _camera == null || _disposed) return;
    _busy = true;
    final canSend = !_uploading && _recovery.canUpload;
    final generation = _generation;
    final worker = _worker!;
    worker
        .analyze(frame, canSend: canSend)
        .then((step) {
          _frameCount++;
          _totalMs += step.elapsedMs;
          if (kDebugMode && _frameCount % 25 == 1) {
            debugPrint(
              'Quest analysis: frame $_frameCount, '
              '${frame.width}x${frame.height}, ${step.elapsedMs} ms, '
              '${step.covers.length} covers',
            );
          }
          if (_disposed || generation != _generation) return;
          _covers = step.covers;
          final upload = step.upload;
          if (upload != null) unawaited(_send(worker, upload));
          notifyListeners();
        })
        .catchError((Object error) {
          // The worker could not analyse this frame; try the next one.
          debugPrint('Quest analysis failed: $error');
        })
        .whenComplete(() => _busy = false);
  }

  Future<void> _send(FrameAnalysisWorker worker, FrameUpload upload) async {
    _uploading = true;
    final generation = _generation;
    bool stale() => _disposed || generation != _generation;
    try {
      final List<ScanCover> covers;
      try {
        covers = await api.scan(upload.jpeg);
      } catch (error) {
        debugPrint('Frame scan failed: $error');
        if (stale()) return;
        _recovery.recordFailure(
          error is RecognitionException
              ? error
              : const RecognitionException(
                  kind: RecognitionErrorKind.unknown,
                  message: 'Unexpected live recognition failure.',
                ),
        );
        notifyListeners();
        return;
      }
      if (stale()) return;
      final wasUnavailable = _recovery.unavailable;
      _recovery.recordSuccess();
      if (wasUnavailable) notifyListeners();
      final List<LiveMatch> matches;
      try {
        matches = await worker.deliver(upload.frameId, covers);
      } catch (error) {
        // The answer arrived but could not be used: not a service fault.
        debugPrint('Frame scan answer failed: $error');
        return;
      }
      if (!stale()) matches.forEach(_matches.add);
    } finally {
      _uploading = false;
    }
  }

  @override
  Future<String?> takePicture() async {
    if (_camera == null) return null;
    try {
      return await channel.takePicture();
    } on PlatformException catch (error) {
      debugPrint('Quest capture failed: ${error.code}');
      return null;
    }
  }

  void _setState(LiveScannerState state) {
    if (_disposed) return;
    _state = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _wanted = false;
    _frames?.cancel();
    if (_camera != null) channel.close();
    _worker?.close();
    _worker = null;
    _matches.close();
    super.dispose();
  }
}
