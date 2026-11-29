import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/services/video_frames.dart';
import 'package:jamscan/vision/gray_image.dart';
import 'package:jamscan/vision/video_sampler.dart';

/// Returns one byte per frame: the frame time in tenths of a second, so a
/// sharpness table can be keyed by it. Times in [unreadable] give null.
class _Frames implements VideoFrameSource {
  _Frames({this.unreadable = const {}});

  final Set<int> unreadable;
  final List<int> requested = [];

  @override
  Future<Duration?> duration(String path) async => null;

  @override
  Future<Uint8List?> frameAt(
    String path,
    Duration at, {
    int maxSide = 960,
  }) async {
    final ms = at.inMilliseconds;
    requested.add(ms);
    if (unreadable.contains(ms)) return null;
    return Uint8List.fromList([ms ~/ 10 % 256]);
  }
}

SharpnessMeasure _table(Map<int, double> byMs, {double otherwise = 1000}) {
  return (jpeg) async => byMs[jpeg.first * 10] ?? otherwise;
}

const _ms = Duration(milliseconds: 1);

void main() {
  test('one window per 500 ms, two candidates each', () async {
    final frames = _Frames();
    final sampler = VideoSampler(frames, measure: _table({}));
    final windows = await sampler.sample('v', _ms * 2000).toList();

    expect(windows.map((w) => w.start.inMilliseconds), [0, 500, 1000, 1500]);
    expect(frames.requested, [125, 375, 625, 875, 1125, 1375, 1625, 1875]);
  });

  test('keeps the sharpest candidate', () async {
    final sampler = VideoSampler(
      _Frames(),
      measure: _table({120: 400, 370: 900}),
    );
    final windows = await sampler.sample('v', _ms * 500).toList();

    expect(windows.single.frame!.at, _ms * 375);
    expect(windows.single.frame!.sharpness, 900);
  });

  test('a window below minSharpness is blurry', () async {
    final sampler = VideoSampler(
      _Frames(),
      measure: _table({120: 100, 370: 140}),
    );
    final windows = await sampler.sample('v', _ms * 500).toList();

    expect(windows.single.blurry, isTrue);
    expect(windows.single.frame, isNull);
  });

  test('unreadable frames are skipped, all unreadable is blurry', () async {
    final sampler = VideoSampler(
      _Frames(unreadable: {125, 625, 875}),
      measure: _table({}),
    );
    final windows = await sampler.sample('v', _ms * 1000).toList();

    expect(windows[0].frame!.at, _ms * 375);
    expect(windows[1].blurry, isTrue);
  });

  test('a video shorter than a window gives one window', () async {
    final frames = _Frames();
    final sampler = VideoSampler(frames, measure: _table({}));
    final windows = await sampler.sample('v', _ms * 300).toList();

    expect(windows, hasLength(1));
    expect(frames.requested, [125]);
    expect(windows.single.frame!.at, _ms * 125);
  });

  test('blurryStretches merges and drops short ones', () {
    SampleWindow blurry(int ms) => SampleWindow(_ms * ms);
    SampleWindow sharp(int ms) =>
        SampleWindow(_ms * ms, SampledFrame(_ms * ms, Uint8List(1), 100));
    final windows = [
      sharp(0),
      sharp(500),
      blurry(1000),
      blurry(1500),
      blurry(2000),
      sharp(2500),
      blurry(3000),
      sharp(3500),
    ];

    final stretches = blurryStretches(windows, _ms * 500);

    expect(stretches, hasLength(1));
    expect(stretches.single.start, _ms * 1000);
    expect(stretches.single.end, _ms * 2500);
  });

  test('jpegSharpness ranks a sharp checkerboard above its blurred copy', () {
    final board = img.Image(width: 400, height: 400);
    for (var y = 0; y < 400; y++) {
      for (var x = 0; x < 400; x++) {
        final on = (x ~/ 10 + y ~/ 10).isEven;
        board.setPixelRgb(x, y, on ? 255 : 0, on ? 255 : 0, on ? 255 : 0);
      }
    }
    final blurred = img.gaussianBlur(board.clone(), radius: 8);

    final sharp = jpegSharpness(img.encodeJpg(board));
    final soft = jpegSharpness(img.encodeJpg(blurred));

    expect(sharp, greaterThan(soft * 4));
  });

  test('GrayImage.fromImage downsizes to maxSide and keeps brightness', () {
    final image = img.Image(width: 640, height: 480);
    img.fill(image, color: img.ColorRgb8(200, 200, 200));

    final grey = GrayImage.fromImage(image, maxSide: 320);

    expect((grey.width, grey.height), (320, 240));
    expect(grey.at(10, 10), closeTo(200, 1));
  });
}
