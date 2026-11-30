import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/video_frames.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('jamscan/video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Future<Object?> Function(MethodCall call) handler;
  final frames = PlatformVideoFrames();

  setUp(() {
    messenger.setMockMethodCallHandler(channel, (call) => handler(call));
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('frameAt sends path, ms and maxSide', () async {
    late MethodCall call;
    handler = (c) async {
      call = c;
      return Uint8List.fromList([1, 2]);
    };
    final bytes = await frames.frameAt(
      '/v.mov',
      const Duration(milliseconds: 1250),
    );
    expect(call.method, 'frameAt');
    expect(call.arguments, {'path': '/v.mov', 'ms': 1250, 'maxSide': 960});
    expect(bytes, [1, 2]);
  });

  test('frameAt maps errors to null', () async {
    handler = (_) async => throw PlatformException(code: 'bad');
    expect(await frames.frameAt('/v.mov', Duration.zero), isNull);
  });

  test('duration maps ms to a Duration and errors to null', () async {
    handler = (c) async {
      expect(c.method, 'duration');
      expect(c.arguments, {'path': '/v.mov'});
      return 61500;
    };
    expect(
      await frames.duration('/v.mov'),
      const Duration(milliseconds: 61500),
    );

    handler = (_) async => null;
    expect(await frames.duration('/v.mov'), isNull);

    handler = (_) async => throw PlatformException(code: 'bad');
    expect(await frames.duration('/v.mov'), isNull);
  });

  test('keepAwake sends on', () async {
    late MethodCall call;
    handler = (c) async {
      call = c;
      return null;
    };
    await frames.keepAwake(true);
    expect(call.method, 'keepAwake');
    expect(call.arguments, {'on': true});
  });
}
