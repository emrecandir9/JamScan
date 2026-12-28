import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/live_scanner.dart';
import 'package:jamscan/services/quest_live_scanner.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/widgets/live_camera_view.dart';

import '../support/fake_live_scanner.dart';

const _methods = MethodChannel('jamscan/quest_camera');
const _frames = EventChannel('jamscan/quest_camera/frames');

/// Stands in for QuestCamera.kt.
class _NativeCamera {
  String permission = 'granted';
  PlatformException? openError;
  Completer<void>? openGate;
  final calls = <String>[];
  MockStreamHandlerEventSink? frameSink;

  void install() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'isQuest':
          return true;
        case 'requestPermission':
          return permission;
        case 'open':
          await openGate?.future;
          if (openError != null) throw openError!;
          return {
            'textureId': 7,
            'width': 1280,
            'height': 960,
            'cameraId': '50',
            'sensorOrientation': 0,
          };
        case 'takePicture':
          return '/cache/quest_capture.jpg';
      }
      return null;
    });
    messenger.setMockStreamHandler(
      _frames,
      MockStreamHandler.inline(
        onListen: (arguments, events) => frameSink = events,
        onCancel: (arguments) => frameSink = null,
      ),
    );
  }

  void uninstall() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_methods, null);
    messenger.setMockStreamHandler(_frames, null);
  }
}

Map<String, Object> _blankFrame({int width = 64, int height = 48}) => {
  'width': width,
  'height': height,
  'y': Uint8List(width * height),
  'u': Uint8List(width * height ~/ 4)..fillRange(0, width * height ~/ 4, 128),
  'v': Uint8List(width * height ~/ 4)..fillRange(0, width * height ~/ 4, 128),
  'yRowStride': width,
  'uvRowStride': width ~/ 2,
  'uvPixelStride': 1,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _NativeCamera native;
  late _CountingScanApi api;
  late QuestLiveScanner scanner;

  setUp(() {
    native = _NativeCamera()..install();
    api = _CountingScanApi();
    scanner = QuestLiveScanner(api: api);
  });

  tearDown(() {
    scanner.dispose();
    native.uninstall();
  });

  test('isQuest is false without the native side', () async {
    native.uninstall();
    expect(await const QuestCameraChannel().isQuest(), isFalse);
  });

  test('start opens the camera into a texture', () async {
    await scanner.start();

    expect(scanner.state, LiveScannerState.running);
    expect(native.calls, ['requestPermission', 'open']);
    expect(scanner.textureId, 7);
    expect(scanner.controller, isNull);
    expect(scanner.previewAspect, 1280 / 960);
    expect(scanner.sensorDegrees, 0);
  });

  test('stop closes the camera', () async {
    await scanner.start();
    await scanner.stop();

    expect(scanner.state, LiveScannerState.idle);
    expect(native.calls.last, 'close');
    expect(scanner.textureId, isNull);
  });

  test('a refusal is not asked again until requestAccess', () async {
    native.permission = 'denied';
    await scanner.start();
    expect(scanner.state, LiveScannerState.permissionDenied);

    await scanner.stop();
    await scanner.start();
    expect(native.calls.where((c) => c == 'requestPermission'), hasLength(1));

    native.permission = 'granted';
    await scanner.requestAccess();
    expect(scanner.state, LiveScannerState.running);
  });

  test('"Don\'t ask again" is reported as permanently denied', () async {
    native.permission = 'permanentlyDenied';
    await scanner.start();
    expect(scanner.state, LiveScannerState.permissionPermanentlyDenied);
  });

  test('a camera that will not open is unavailable', () async {
    native.openError = PlatformException(code: 'unavailable');
    await scanner.start();
    expect(scanner.state, LiveScannerState.unavailable);
    expect(scanner.textureId, isNull);
  });

  test('takePicture returns the native JPEG only while running', () async {
    expect(await scanner.takePicture(), isNull);
    await scanner.start();
    expect(await scanner.takePicture(), '/cache/quest_capture.jpg');
  });

  test('streamed frames are analysed', () async {
    await scanner.start();
    expect(native.frameSink, isNotNull);

    native.frameSink!.success(_blankFrame());
    for (var i = 0; i < 100 && scanner.analysedFrames == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(scanner.analysedFrames, 1);
    expect(scanner.covers, isEmpty);
    await _until(() => api.calls == 1);
  });

  test(
    'a camera lost after opening becomes unavailable, then reopens',
    () async {
      await scanner.start();
      native.frameSink!.error(code: 'unavailable', message: 'disconnected');
      await Future<void>.delayed(Duration.zero);

      expect(scanner.state, LiveScannerState.unavailable);
      expect(scanner.textureId, isNull);
      expect(native.frameSink, isNull);

      await scanner.start();
      expect(scanner.state, LiveScannerState.running);
      expect(native.calls.where((c) => c == 'open'), hasLength(2));
    },
  );

  test('pausing analysis stops the native frame stream', () async {
    await scanner.start();
    expect(native.frameSink, isNotNull);

    scanner.analysisPaused = true;
    await Future<void>.delayed(Duration.zero);
    expect(native.frameSink, isNull);

    scanner.analysisPaused = false;
    await Future<void>.delayed(Duration.zero);
    expect(native.frameSink, isNotNull);
  });

  test('stopping while the camera opens ends idle, not failed', () async {
    native.openGate = Completer<void>();
    native.openError = PlatformException(code: 'unavailable');
    final starting = scanner.start();
    await _until(() => native.calls.contains('open'));
    final stopping = scanner.stop();
    native.openGate!.complete();
    await Future.wait([starting, stopping]);

    expect(scanner.state, LiveScannerState.idle);
  });

  test('disposing while the camera opens closes it again', () async {
    final early = QuestLiveScanner(api: api);
    native.openGate = Completer<void>();
    unawaited(early.start());
    await _until(() => native.calls.contains('open'));
    early.dispose();
    native.openGate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(native.calls.last, 'close');
  });

  test('a rate limit is reported and its wait is respected', () async {
    api.error = const RecognitionException(
      kind: RecognitionErrorKind.rateLimited,
      message: 'Too many requests.',
      retryAfter: Duration(minutes: 1),
    );
    await scanner.start();
    native.frameSink!.success(_blankFrame());
    await _until(() => scanner.serviceUnavailable);
    expect(scanner.recognitionError?.kind, RecognitionErrorKind.rateLimited);

    native.frameSink!.success(_blankFrame());
    await _until(() => scanner.analysedFrames == 2);
    expect(api.calls, 1);

    await scanner.stop();
    expect(scanner.serviceUnavailable, isFalse);
  });

  test('a failure that arrives after stopping is ignored', () async {
    api.gate = Completer<void>();
    api.error = const RecognitionException(
      kind: RecognitionErrorKind.unknown,
      message: 'Late failure.',
    );
    await scanner.start();
    native.frameSink!.success(_blankFrame());
    await _until(() => api.calls == 1);

    await scanner.stop();
    api.gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(scanner.serviceUnavailable, isFalse);
  });

  test('questFrame copies the native plane layout', () {
    final frame = questFrame(_blankFrame(width: 8, height: 4));
    expect(frame.width, 8);
    expect(frame.height, 4);
    expect(frame.yRowStride, 8);
    expect(frame.uvRowStride, 4);
    expect(frame.uvPixelStride, 1);
    expect(frame.rotationDegrees, 0);
    expect(frame.rgbAt(0, 0), (0, 0, 0));
  });

  testWidgets('LiveCameraView shows a native texture preview', (tester) async {
    final fake = _TextureScanner();
    await tester.pumpWidget(MaterialApp(home: LiveCameraView(scanner: fake)));

    final texture = tester.widget<Texture>(find.byType(Texture));
    expect(texture.textureId, 7);
    expect(find.byKey(const Key('scan.coverOverlay')), findsOneWidget);
  });
}

/// Answers every frame with no albums and counts the frames sent.
class _CountingScanApi implements FrameScanApi {
  int calls = 0;
  RecognitionException? error;
  Completer<void>? gate;

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    calls++;
    await gate?.future;
    if (error != null) throw error!;
    return const [];
  }
}

class _TextureScanner extends FakeLiveScanner {
  @override
  int? get textureId => 7;
  @override
  double get previewAspect => 4 / 3;
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(condition(), isTrue);
}
