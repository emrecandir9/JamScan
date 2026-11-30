import 'dart:async';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/live_scanner.dart';

/// A back camera that zooms from 1x to 4x and never sends a frame.
class _FakeCameraPlatform extends CameraPlatform {
  int _nextId = 1;
  final zoomRequests = <(int, double)>[];

  /// While set, zoom requests wait for it.
  Completer<void>? zoomGate;

  @override
  Future<List<CameraDescription>> availableCameras() async => const [
    CameraDescription(
      name: 'back',
      lensDirection: CameraLensDirection.back,
      sensorOrientation: 90,
    ),
  ];

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings mediaSettings,
  ) async => _nextId++;

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {}

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          1280,
          720,
          ExposureMode.auto,
          true,
          FocusMode.auto,
          true,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) =>
      StreamController<CameraErrorEvent>().stream;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      StreamController<DeviceOrientationChangedEvent>().stream;

  @override
  bool supportsImageStreaming() => true;

  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int cameraId, {
    CameraImageStreamOptions? options,
  }) => StreamController<CameraImageData>().stream;

  @override
  Future<double> getMinZoomLevel(int cameraId) async => 1;

  @override
  Future<double> getMaxZoomLevel(int cameraId) async => 4;

  @override
  Future<void> setZoomLevel(int cameraId, double zoom) async {
    zoomRequests.add((cameraId, zoom));
    await zoomGate?.future;
  }

  @override
  Future<void> dispose(int cameraId) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeCameraPlatform camera;
  late CameraLiveScanner scanner;

  setUp(() {
    camera = _FakeCameraPlatform();
    CameraPlatform.instance = camera;
    // Camera permission is granted.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter.baseflow.com/permissions/methods'),
          (call) async => {
            for (final permission in call.arguments as List) permission: 1,
          },
        );
    scanner = CameraLiveScanner(api: MockFrameScanApi());
  });

  tearDown(() => scanner.dispose());

  test('zoom is clamped to the camera range', () async {
    await scanner.start();
    expect(scanner.state, LiveScannerState.running);
    expect((scanner.zoomLevel, scanner.minZoom, scanner.maxZoom), (1, 1, 4));

    await scanner.setZoomLevel(10);
    expect(scanner.zoomLevel, 4);

    await scanner.setZoomLevel(0.3);
    expect(scanner.zoomLevel, 1);

    await scanner.setZoomLevel(2.5);
    expect(scanner.zoomLevel, 2.5);
    expect(camera.zoomRequests.map((r) => r.$2), [4, 1, 2.5]);
  });

  test('zoom goes back to 1x when the camera opens again', () async {
    await scanner.start();
    await scanner.setZoomLevel(3);

    await scanner.stop();
    expect(scanner.zoomLevel, 1);
    await scanner.start();

    expect(scanner.controller!.cameraId, 2);
    expect((scanner.zoomLevel, scanner.maxZoom), (1, 4));
    // The new camera starts unzoomed; it is not asked for the old level.
    expect(camera.zoomRequests, [(1, 3.0)]);
  });

  test(
    'a pinch sends only the latest level while the camera is busy',
    () async {
      await scanner.start();
      camera.zoomGate = Completer();

      final first = scanner.setZoomLevel(1.5);
      for (final level in [1.6, 1.7, 1.8]) {
        await scanner.setZoomLevel(level);
      }
      expect(scanner.zoomLevel, 1.8);
      camera.zoomGate!.complete();
      await first;

      expect(camera.zoomRequests.map((r) => r.$2), [1.5, 1.8]);
    },
  );

  test('zooming without an open camera does nothing', () async {
    await scanner.setZoomLevel(3);
    expect(scanner.zoomLevel, 1);
    expect(camera.zoomRequests, isEmpty);

    final none = UnavailableLiveScanner();
    await none.setZoomLevel(3);
    expect(none.zoomLevel, 1);
  });
}
