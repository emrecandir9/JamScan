import 'dart:async';
import 'dart:isolate';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

import 'live_recognition_recovery.dart';
import 'recognition_error.dart';
import '../vision/camera_frame.dart';
import '../vision/frame_scanner.dart';
import 'frame_scan_api.dart';

enum LiveScannerState {
  idle,
  starting,
  running,
  permissionDenied,
  permissionPermanentlyDenied,

  /// No camera, or it failed to open. The scan page falls back to the
  /// system camera app.
  unavailable,
}

/// Live camera preview plus whole-frame recognition on sampled frames
/// (S3-03): sharp frames go to the server, which finds the albums and
/// their outlines; the phone follows the outlines between answers.
/// Screens listen to it for [covers] and [state].
abstract class LiveScanner extends ChangeNotifier {
  LiveScannerState get state;

  /// The plugin controller for `CameraPreview`; `null` unless running.
  CameraController? get controller;

  /// A Flutter texture showing the preview, for scanners that draw it
  /// natively instead of through [controller] (the Meta Quest camera).
  int? get textureId => null;

  /// Outlines of recognised covers in the latest analysed frame, in
  /// sensor coordinates.
  List<CoverSnapshot> get covers;

  /// Albums found in the camera view, each once per scanning session.
  Stream<LiveMatch> get matches;

  /// The last request to the recognition service failed.
  bool get serviceUnavailable;

  /// Typed information about the most recent recognition failure.
  ///
  /// The default preserves compatibility with existing fake scanners.
  RecognitionException? get recognitionError => null;

  /// Clockwise rotation, in degrees, that makes the analysed frames (and
  /// so [covers]) upright: the camera's `sensorOrientation` on Android, 0 on
  /// iOS, which already turns the frames to match the device.
  int get sensorDegrees;

  /// Width / height of the upright preview.
  double get previewAspect;

  /// Average analysis time per frame, for diagnostics.
  double get averageAnalysisMs;
  int get analysedFrames;

  /// Opens the camera. After the user refused camera access, this does
  /// not ask again; [requestAccess] does.
  Future<void> start();
  Future<void> stop();

  /// Asks for camera access again (the user tapped "Allow camera access"),
  /// then starts.
  Future<void> requestAccess();

  /// Stops analysing frames (for example while another page is on top)
  /// without closing the camera.
  bool get analysisPaused;
  set analysisPaused(bool value);

  /// Takes a full-resolution photo with the live camera. Returns the file
  /// path, or `null` when it failed.
  Future<String?> takePicture();

  /// Camera zoom factor, between [minZoom] and [maxZoom]. Zoom applies to
  /// the analysed frames too, so distant covers reach the server larger.
  /// It goes back to 1 whenever the camera is opened again. Scanners
  /// without a camera stay at 1.
  double get zoomLevel => 1;
  double get minZoom => 1;
  double get maxZoom => 1;

  /// Zooms the camera to [level], clamped to [minZoom]..[maxZoom]. Does not
  /// notify listeners: only the pinch gesture that calls it shows the zoom.
  Future<void> setZoomLevel(double level) async {}
}

/// Stand-in for tests and devices without a usable camera.
class UnavailableLiveScanner extends LiveScanner {
  @override
  LiveScannerState get state => LiveScannerState.unavailable;
  @override
  CameraController? get controller => null;
  @override
  List<CoverSnapshot> get covers => const [];
  @override
  Stream<LiveMatch> get matches => const Stream.empty();
  @override
  bool get serviceUnavailable => false;
  @override
  int get sensorDegrees => 90;
  @override
  double get previewAspect => 3 / 4;
  @override
  double get averageAnalysisMs => 0;
  @override
  int get analysedFrames => 0;
  @override
  bool analysisPaused = false;
  @override
  Future<void> start() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> requestAccess() async {}
  @override
  Future<String?> takePicture() async => null;
}

/// [LiveScanner] backed by the `camera` plugin. Frames are sampled at most
/// every [frameInterval] and analysed in a background isolate; frames that
/// arrive while the isolate is busy are dropped, so the preview never lags.
/// At most one frame is with [api] at a time.
class CameraLiveScanner extends LiveScanner {
  CameraLiveScanner({
    required this.api,
    this.frameInterval = const Duration(milliseconds: 200),
    this.retryDelay = const Duration(seconds: 2),
  }) {
    _recovery = LiveRecognitionRecovery(retryDelay: retryDelay);
  }

  final FrameScanApi api;
  final Duration frameInterval;

  /// Wait after a failed request before sending another frame.
  final Duration retryDelay;

  LiveScannerState _state = LiveScannerState.idle;
  CameraController? _controller;
  FrameAnalysisWorker? _worker;
  List<CoverSnapshot> _covers = const [];
  final _matches = StreamController<LiveMatch>.broadcast();
  bool _busy = false;
  bool _uploading = false;

  bool _disposed = false;

  bool _paused = false;
  DateTime _lastFrame = DateTime.fromMillisecondsSinceEpoch(0);
  int _frames = 0;
  int _totalMs = 0;
  double _zoom = 1;
  double _minZoom = 1;
  double _maxZoom = 1;
  bool _zooming = false;
  late final LiveRecognitionRecovery _recovery;

  /// Identifies the current camera analysis lifecycle.
  ///
  /// Responses from earlier lifecycles must not modify the active screen.
  int _generation = 0;

  /// Whether the camera should be open. Start and stop requests only set
  /// this; [_reconcile] then opens or closes the camera, one step at a
  /// time, until it matches. Lifecycle events can arrive in any order (a
  /// permission dialog pauses the app in the middle of a start), and the
  /// last request always wins.
  bool _wanted = false;
  bool _refused = false;
  Future<void>? _transition;

  @override
  LiveScannerState get state => _state;
  @override
  CameraController? get controller => _controller;
  @override
  List<CoverSnapshot> get covers => _covers;
  @override
  Stream<LiveMatch> get matches => _matches.stream;
  @override
  bool get serviceUnavailable => _recovery.unavailable;

  @override
  RecognitionException? get recognitionError => _recovery.error;
  @override
  int get sensorDegrees => _frameDegrees;
  int _frameDegrees = 90;
  int get _cameraDegrees => _controller?.description.sensorOrientation ?? 90;
  @override
  double get previewAspect {
    final size = _controller?.value.previewSize;
    if (size == null) return 3 / 4;
    // previewSize is reported in sensor orientation (landscape).
    final upright = _cameraDegrees % 180 == 90;
    return upright ? size.height / size.width : size.width / size.height;
  }

  @override
  double get averageAnalysisMs => _frames == 0 ? 0 : _totalMs / _frames;
  @override
  int get analysedFrames => _frames;
  @override
  double get zoomLevel => _zoom;
  @override
  double get minZoom => _minZoom;
  @override
  double get maxZoom => _maxZoom;

  @override
  bool get analysisPaused => _paused;
  @override
  set analysisPaused(bool value) {
    if (_paused == value || _disposed) return;

    _paused = value;

    // Invalidate pending results from before the lifecycle transition.
    _generation++;

    if (value) {
      _covers = const [];
      _worker?.reset();
      notifyListeners();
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
      if (_wanted && _controller == null && !_refused) {
        if (!await _open()) return;
      } else if (!_wanted && _controller != null) {
        await _close();
      } else {
        return;
      }
    }
  }

  /// Returns false when the camera cannot be opened (no permission, no
  /// camera), so [_settle] stops trying until the user acts.
  Future<bool> _open() async {
    _setState(LiveScannerState.starting);
    final permission = await Permission.camera.request();
    if (permission.isPermanentlyDenied || !permission.isGranted) {
      _refused = true;
      _setState(
        permission.isPermanentlyDenied
            ? LiveScannerState.permissionPermanentlyDenied
            : LiveScannerState.permissionDenied,
      );
      return false;
    }
    if (!_wanted) {
      _setState(LiveScannerState.idle);
      return true;
    }

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        _setState(LiveScannerState.unavailable);
        return false;
      }
      final back = cameras.where(
        (c) => c.lensDirection == CameraLensDirection.back,
      );
      final controller = CameraController(
        back.isNotEmpty ? back.first : cameras.first,
        ResolutionPreset.high,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      _controller = controller;
      await controller.initialize();
      _minZoom = await controller.getMinZoomLevel();
      _maxZoom = await controller.getMaxZoomLevel();
      _zoom = 1.0.clamp(_minZoom, _maxZoom);
      _worker ??= await FrameAnalysisWorker.spawn();
      await controller.startImageStream(_onImage);
      _setState(LiveScannerState.running);
      return true;
    } on CameraException catch (error) {
      debugPrint('Live camera unavailable: ${error.code}');
      await _disposeController();
      final denied = error.code == 'CameraAccessDenied';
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
    // Ignore responses originating from the camera being closed.
    _generation++;

    await _disposeController();

    _covers = const [];
    _recovery.reset();
    _worker?.reset();

    if (!_disposed) {
      _setState(LiveScannerState.idle);
    }
  }

  void _onImage(CameraImage image) {
    if (_disposed || !_wanted || _busy || _paused || image.planes.length < 2) {
      return;
    }

    final now = DateTime.now();

    if (now.difference(_lastFrame) < frameInterval) return;

    final worker = _worker;

    if (worker == null) return;

    _lastFrame = now;
    _busy = true;

    final generation = _generation;

    final frame = copyCameraFrame(image, _cameraDegrees);

    _frameDegrees = frame.rotationDegrees;

    final canSend = !_uploading && _recovery.canUpload;

    worker
        .analyze(frame, canSend: canSend)
        .then((step) {
          if (!_isCurrent(generation)) return;

          _frames++;
          _totalMs += step.elapsedMs;

          if (kDebugMode && _frames % 25 == 1) {
            debugPrint(
              'Live analysis: frame $_frames, '
              '${image.width}x${image.height}, '
              '${step.elapsedMs} ms, '
              '${step.covers.length} covers',
            );
          }

          _covers = step.covers;

          final upload = step.upload;

          if (upload != null && !_uploading && _recovery.canUpload) {
            unawaited(_send(worker, upload));
          }

          notifyListeners();
        })
        .catchError((Object error) {
          // Local frame analysis errors are not backend service failures.
          debugPrint('Live analysis failed: $error');
        })
        .whenComplete(() => _busy = false);
  }

  bool _isCurrent(int generation) {
    return !_disposed && _wanted && !_paused && generation == _generation;
  }

  /// Sends one eligible camera frame.
  ///
  /// Only one logical frame request can be active at a time.
  /// Failed requests are followed by a recovery waiting period.
  Future<void> _send(FrameAnalysisWorker worker, FrameUpload upload) async {
    if (_disposed ||
        !_wanted ||
        _paused ||
        _uploading ||
        !_recovery.canUpload) {
      return;
    }

    _uploading = true;

    final generation = _generation;

    try {
      final List<ScanCover> covers;

      try {
        covers = await api.scan(upload.jpeg);
      } on RecognitionException catch (error) {
        if (_isCurrent(generation)) {
          _recordRecognitionFailure(error);
        }

        return;
      } catch (error) {
        if (_isCurrent(generation)) {
          _recordRecognitionFailure(
            const RecognitionException(
              kind: RecognitionErrorKind.unknown,
              message: 'Unexpected live recognition failure.',
            ),
          );
        }

        debugPrint('Unexpected frame scan failure: $error');

        return;
      }

      // Do not display results from an obsolete camera lifecycle.
      if (!_isCurrent(generation)) return;

      final wasUnavailable = _recovery.unavailable;

      // An empty successful response also means the backend has recovered.
      _recovery.recordSuccess();

      if (wasUnavailable) {
        notifyListeners();
      }

      final List<LiveMatch> matches;

      try {
        matches = await worker.deliver(upload.frameId, covers);
      } catch (error) {
        // The server answered successfully. A local tracking failure
        // must not be reported as a network or server error.
        debugPrint('Frame scan answer failed: $error');

        return;
      }

      if (!_isCurrent(generation)) return;

      for (final match in matches) {
        if (!_matches.isClosed) {
          _matches.add(match);
        }
      }
    } finally {
      // Release the logical upload slot regardless of the result.
      _uploading = false;
    }
  }

  void _recordRecognitionFailure(RecognitionException error) {
    if (_disposed) return;

    _recovery.recordFailure(error);

    debugPrint('Frame scan failed: ${error.kind}');

    notifyListeners();
  }

  @override
  Future<String?> takePicture() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return null;
    try {
      final photo = await controller.takePicture();
      return photo.path;
    } on CameraException catch (error) {
      debugPrint('Live capture failed: ${error.code}');
      return null;
    }
  }

  @override
  Future<void> setZoomLevel(double level) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    _zoom = level.clamp(_minZoom, _maxZoom);
    // A pinch asks for a new level every frame. One request at a time goes
    // to the camera, always with the latest level.
    if (_zooming) return;
    _zooming = true;
    try {
      double sent;
      do {
        sent = _zoom;
        await controller.setZoomLevel(sent);
      } while (sent != _zoom && identical(controller, _controller));
    } on Exception catch (error) {
      debugPrint('Camera zoom failed: $error');
    } finally {
      _zooming = false;
    }
  }

  Future<void> _disposeController() async {
    final controller = _controller;
    _controller = null;
    _zoom = _minZoom = _maxZoom = 1;
    if (controller == null) return;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
    } on CameraException {
      // Already stopped.
    }
    await controller.dispose();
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
    _generation++;

    _recovery.reset();

    unawaited(_disposeController());

    _worker?.close();

    unawaited(_matches.close());

    super.dispose();
  }
}

/// Copies the plugin's plane buffers, which are only valid during the
/// stream callback.
///
/// Android sends three planes (Y, U, V) in the sensor's orientation. iOS
/// sends two (Y, then Cb and Cr interleaved, NV12) and turns the frame to
/// match the device, so a portrait frame is already upright. The app runs
/// in portrait, so a frame needs [sensorDegrees] of rotation only while it
/// is landscape.
@visibleForTesting
CameraFrame copyCameraFrame(CameraImage image, int sensorDegrees) {
  final y = image.planes[0];
  final Uint8List u;
  final Uint8List v;
  final int uvPixelStride;
  if (image.planes.length == 2) {
    u = Uint8List.fromList(image.planes[1].bytes);
    v = Uint8List.sublistView(u, 1);
    uvPixelStride = 2;
  } else {
    u = Uint8List.fromList(image.planes[1].bytes);
    v = Uint8List.fromList(image.planes[2].bytes);
    uvPixelStride = image.planes[1].bytesPerPixel ?? 1;
  }
  return CameraFrame(
    width: image.width,
    height: image.height,
    y: Uint8List.fromList(y.bytes),
    yRowStride: y.bytesPerRow,
    u: u,
    v: v,
    uvRowStride: image.planes[1].bytesPerRow,
    uvPixelStride: uvPixelStride,
    rotationDegrees: image.width > image.height ? sensorDegrees : 0,
  );
}

/// A long-lived isolate that owns a [FrameScanner], so tracking state
/// survives between frames. Requests are answered in the order sent.
/// Shared with the Meta Quest scanner.
class FrameAnalysisWorker {
  FrameAnalysisWorker._(this._isolate, this._commands, this._results);

  final Isolate _isolate;
  final SendPort _commands;
  final StreamIterator<Object?> _results;
  Future<void> _queue = Future.value();

  static Future<FrameAnalysisWorker> spawn() async {
    final fromWorker = ReceivePort();
    final isolate = await Isolate.spawn(_main, fromWorker.sendPort);
    final results = StreamIterator<Object?>(fromWorker);
    await results.moveNext();
    return FrameAnalysisWorker._(
      isolate,
      results.current! as SendPort,
      results,
    );
  }

  Future<T> _ask<T>(Object message) {
    final completer = Completer<T>();
    _queue = _queue.then((_) async {
      _commands.send(message);
      if (!await _results.moveNext()) {
        completer.completeError(StateError('The worker was closed.'));
        return;
      }
      final reply = _results.current;
      if (reply is _Failure) {
        completer.completeError(StateError(reply.message));
      } else {
        completer.complete(reply as T);
      }
    });
    return completer.future;
  }

  Future<ScanStep> analyze(CameraFrame frame, {required bool canSend}) =>
      _ask((frame, canSend));

  Future<List<LiveMatch>> deliver(int frameId, List<ScanCover> covers) =>
      _ask((frameId, covers));

  /// Queued like the requests, so an analysis or answer sent before the
  /// reset cannot land after it.
  void reset() {
    _queue = _queue.then((_) => _commands.send('reset'));
  }

  void close() {
    _commands.send(null);
    _isolate.kill(priority: Isolate.beforeNextEvent);
    _results.cancel();
  }

  static void _main(SendPort toMain) {
    final commands = ReceivePort();
    toMain.send(commands.sendPort);
    final scanner = FrameScanner();
    commands.listen((message) {
      // Every request gets exactly one reply, even when it fails: an
      // exception here would otherwise kill the isolate and leave the
      // scanner waiting for ever.
      Object reply(Object Function() work) {
        try {
          return work();
        } on Object catch (error) {
          return _Failure('$error');
        }
      }

      switch (message) {
        case null:
          commands.close();
        case 'reset':
          scanner.reset();
        case (final CameraFrame frame, final bool canSend):
          toMain.send(reply(() => scanner.analyze(frame, canSend: canSend)));
        case (final int frameId, final List<ScanCover> covers):
          toMain.send(reply(() => scanner.deliver(frameId, covers)));
      }
    });
  }
}

/// The worker's reply when a request threw.
class _Failure {
  const _Failure(this.message);

  final String message;
}
