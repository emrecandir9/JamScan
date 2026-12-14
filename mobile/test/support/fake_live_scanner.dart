import 'dart:async';

import 'package:jamscan/services/recognition_error.dart';
import 'package:camera/camera.dart';
import 'package:jamscan/services/live_scanner.dart';
import 'package:jamscan/vision/frame_scanner.dart';

/// A live scanner without a camera, whose state tests can set.
class FakeLiveScanner extends LiveScanner {
  FakeLiveScanner({this.startsAs = LiveScannerState.running});

  /// The state [start] moves to.
  LiveScannerState startsAs;
  String? picturePath = '/nonexistent/jamscan-live-photo.jpg';

  LiveScannerState _state = LiveScannerState.idle;
  List<CoverSnapshot> _covers = const [];
  int startCalls = 0;
  int stopCalls = 0;
  int pictureCalls = 0;

  @override
  LiveScannerState get state => _state;
  RecognitionException? _recognitionError;

  @override
  RecognitionException? get recognitionError => _recognitionError;

  set recognitionError(RecognitionException? value) {
    _recognitionError = value;
    notifyListeners();
  }

  @override
  CameraController? get controller => null;
  @override
  List<CoverSnapshot> get covers => _covers;
  set covers(List<CoverSnapshot> value) {
    _covers = value;
    notifyListeners();
  }

  final matchController = StreamController<LiveMatch>.broadcast();

  @override
  Stream<LiveMatch> get matches => matchController.stream;

  bool _unavailable = false;
  @override
  bool get serviceUnavailable => _unavailable;
  set serviceUnavailable(bool value) {
    _unavailable = value;
    notifyListeners();
  }

  @override
  int get sensorDegrees => 90;
  @override
  double get previewAspect => 9 / 16;
  @override
  double get averageAnalysisMs => 0;
  @override
  int get analysedFrames => 0;
  @override
  bool analysisPaused = false;

  @override
  double zoomLevel = 1;
  @override
  double maxZoom = 1;

  @override
  Future<void> setZoomLevel(double level) async {
    zoomLevel = level.clamp(minZoom, maxZoom);
  }

  @override
  Future<void> start() async {
    startCalls++;
    _state = startsAs;
    notifyListeners();
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    if (_state == LiveScannerState.running) {
      _state = LiveScannerState.idle;
      notifyListeners();
    }
  }

  int accessRequests = 0;

  @override
  Future<void> requestAccess() async {
    accessRequests++;
    await start();
  }

  @override
  Future<String?> takePicture() async {
    pictureCalls++;
    return picturePath;
  }
}
