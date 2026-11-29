import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/vision/camera_frame.dart';
import 'package:jamscan/vision/frame_scanner.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/gray_image.dart';

import 'scene.dart';

const width = 320;
const height = 240;

/// A camera frame with neutral chroma, rows padded like many phones do.
CameraFrame toFrame(GrayImage grey, {int rotation = 0, int padding = 16}) {
  final stride = grey.width + padding;
  final y = Uint8List(stride * grey.height);
  for (var row = 0; row < grey.height; row++) {
    y.setRange(
      row * stride,
      row * stride + grey.width,
      grey.pixels,
      row * grey.width,
    );
  }
  final chroma = Uint8List(stride * grey.height ~/ 2)
    ..fillRange(0, stride * grey.height ~/ 2, 128);
  return CameraFrame(
    width: grey.width,
    height: grey.height,
    y: y,
    yRowStride: stride,
    u: chroma,
    v: chroma,
    uvRowStride: stride,
    uvPixelStride: 2,
    rotationDegrees: rotation,
  );
}

/// A textured cover on a textured shelf; both moved by [shift], as when the
/// camera pans.
CameraFrame scene(
  List<Point2>? corners, {
  Point2 shift = const Point2(0, 0),
  int seed = 1,
  Artwork artwork = texturedArtwork,
}) => toFrame(
  renderScene(
    width: width,
    height: height,
    covers: [
      if (corners != null)
        PlacedCover([for (final c in corners) c + shift], artwork),
    ],
    background: (x, y) =>
        (255 * shelf(x - shift.x + 40, y - shift.y + 40)).round(),
    seed: seed,
    noise: 3,
  ),
);

final cover = square(100, 60, 120);

ApiCandidate release(String id) =>
    ApiCandidate(releaseId: id, artist: 'Artist', title: 'Album $id', score: 1);

/// The server's answer for a cover at [corners] (pixels of an upright,
/// unrotated frame).
ScanCover found(
  String id,
  List<Point2> corners, {
  ScanMethod method = ScanMethod.geometry,
}) => ScanCover(
  release: release(id),
  corners: [for (final c in corners) Point2(c.x / width, c.y / height)],
  method: method,
);

double cornerError(Quad shown, List<Point2> expected) {
  final pixels = shown.scale(width.toDouble(), height.toDouble());
  return pixels.meanCornerDistance(Quad(expected));
}

void main() {
  test('sends a frame only when allowed', () {
    final scanner = FrameScanner();

    expect(scanner.analyze(scene(cover)).upload, isNull);
    expect(scanner.analyze(scene(cover), canSend: true).upload, isNotNull);
  });

  test('does not send a frame much blurrier than the ones before', () {
    final scanner = FrameScanner();
    scanner.analyze(scene(cover));
    final blurry = renderScene(
      width: width,
      height: height,
      covers: const [],
      background: (x, y) => 128,
      noise: 0,
    );

    expect(scanner.analyze(toFrame(blurry), canSend: true).upload, isNull);
  });

  test('uploads the frame upright', () {
    // A 90-degree sensor: the upright top of the picture is the frame's
    // left side. The left third is bright.
    final grey = renderScene(
      width: width,
      height: height,
      covers: const [],
      background: (x, y) => x < width / 3 ? 230 : 30,
      noise: 0,
    );

    final upload = FrameScanner()
        .analyze(toFrame(grey, rotation: 90), canSend: true)
        .upload!;

    final image = img.decodeJpg(upload.jpeg)!;
    expect((image.width, image.height), (height, width));
    expect(image.getPixel(120, 20).luminance, greaterThan(200));
    expect(image.getPixel(120, 300).luminance, lessThan(60));
  });

  test('a found album is reported once, with its cover cut out', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;

    final matches = scanner.deliver(sent.frameId, [found('a', cover)]);

    expect(matches.single.release.releaseId, 'a');
    final crop = img.decodeJpg(matches.single.jpeg)!;
    expect(crop.width, crop.height);

    final again = scanner.analyze(scene(cover), canSend: true).upload!;
    expect(scanner.deliver(again.frameId, [found('a', cover)]), isEmpty);
  });

  test('an outline catches up with the camera that moved meanwhile', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;
    // Three frames go by while the server works.
    for (var i = 1; i <= 3; i++) {
      scanner.analyze(scene(cover, shift: Point2(6.0 * i, 2.0 * i), seed: i));
    }

    scanner.deliver(sent.frameId, [found('a', cover)]);
    final next = scanner.analyze(
      scene(cover, shift: const Point2(24, 8), seed: 4),
    );

    final moved = [for (final c in cover) c + const Point2(24, 8)];
    expect(next.covers.single.releaseId, 'a');
    expect(cornerError(next.covers.single.quad, moved), lessThan(2));
  });

  test('shows no outline before the server answers', () {
    final scanner = FrameScanner();
    scanner.analyze(scene(cover), canSend: true);

    expect(scanner.analyze(scene(cover)).covers, isEmpty);
  });

  test('an outline is dropped when its cover leaves the view', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.deliver(sent.frameId, [found('a', cover)]);
    expect(scanner.analyze(scene(cover)).covers, hasLength(1));

    expect(scanner.analyze(scene(null, seed: 5)).covers, isEmpty);
  });

  test('an outline is dropped after two answers without it', () {
    final scanner = FrameScanner();
    var sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.deliver(sent.frameId, [found('a', cover)]);

    for (var answers = 1; answers <= 2; answers++) {
      sent = scanner.analyze(scene(cover), canSend: true).upload!;
      scanner.deliver(sent.frameId, const []);
      final shown = scanner.analyze(scene(cover)).covers;
      expect(shown, answers == 1 ? hasLength(1) : isEmpty);
    }
  });

  test('a look-alike answer counts once a second answer agrees', () {
    final scanner = FrameScanner();
    final first = scanner.analyze(scene(cover), canSend: true).upload!;

    final once = scanner.deliver(first.frameId, [
      found('dark', cover, method: ScanMethod.appearance),
    ]);
    expect(once, isEmpty);
    expect(scanner.analyze(scene(cover)).covers, isEmpty);

    final second = scanner.analyze(scene(cover), canSend: true).upload!;
    final twice = scanner.deliver(second.frameId, [
      found('dark', cover, method: ScanMethod.appearance),
    ]);
    expect(twice.single.release.releaseId, 'dark');
    expect(scanner.analyze(scene(cover)).covers, hasLength(1));
  });

  test('ignores an answer for a frame it did not send', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.reset();

    expect(scanner.deliver(sent.frameId, [found('a', cover)]), isEmpty);
    expect(scanner.analyze(scene(cover)).covers, isEmpty);
  });

  test('crops a sideways sleeve upright from the artwork corners', () {
    // The sleeve is turned a quarter clockwise in the frame: its top edge,
    // bright, runs down the right side of the outline.
    int turned(double u, double v) => u > 0.75 ? 235 : 30;
    final scanner = FrameScanner();
    final sent = scanner
        .analyze(scene(cover, artwork: turned), canSend: true)
        .upload!;
    // Artwork order: the sleeve's top-left corner is the outline's
    // top-right.
    final artwork = [cover[1], cover[2], cover[3], cover[0]];

    final crop = img.decodeJpg(
      scanner.deliver(sent.frameId, [found('a', artwork)]).single.jpeg,
    )!;

    expect(crop.getPixel(crop.width ~/ 2, 20).luminance, greaterThan(200));
    expect(
      crop.getPixel(crop.width ~/ 2, crop.height - 20).luminance,
      lessThan(60),
    );
  });

  test('look-alike answers far apart do not confirm each other', () {
    final scanner = FrameScanner();
    List<LiveMatch> answer(List<ScanCover> covers) {
      final sent = scanner.analyze(scene(cover), canSend: true).upload!;
      return scanner.deliver(sent.frameId, covers);
    }

    final lookAlike = found('dark', cover, method: ScanMethod.appearance);
    expect(answer([lookAlike]), isEmpty);
    for (var i = 0; i < 5; i++) {
      answer(const []);
    }

    expect(answer([lookAlike]), isEmpty);
    expect(answer([lookAlike]), hasLength(1));
  });

  test('two copies of a look-alike in one answer are one vote', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;
    final lookAlike = found('dark', cover, method: ScanMethod.appearance);

    expect(scanner.deliver(sent.frameId, [lookAlike, lookAlike]), isEmpty);
  });

  test('a confirmation resets the misses even when it cannot be drawn', () {
    final scanner = FrameScanner(history: 2);
    var sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.deliver(sent.frameId, [found('a', cover)]);
    sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.deliver(sent.frameId, const []);
    // Confirmed again, but the sent frame has left the history.
    sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner
      ..analyze(scene(cover))
      ..analyze(scene(cover))
      ..deliver(sent.frameId, [found('a', cover)]);
    sent = scanner.analyze(scene(cover), canSend: true).upload!;
    scanner.deliver(sent.frameId, const []);

    expect(scanner.analyze(scene(cover)).covers, hasLength(1));
  });

  test('an outline with three corners in a line is skipped', () {
    final scanner = FrameScanner();
    final sent = scanner.analyze(scene(cover), canSend: true).upload!;
    const line = [
      Point2(10, 10),
      Point2(20, 20),
      Point2(30, 30),
      Point2(5, 40),
    ];

    expect(scanner.deliver(sent.frameId, [found('a', line)]), isEmpty);
  });

  test('carries an outline forward in a full-size sideways camera frame', () {
    // 1280 x 720 from a 90-degree sensor, as on most Android phones; the
    // grey frames are downscaled 4 times. Corners are in sensor pixels.
    final sensorCover = square(400, 200, 300);
    CameraFrame big(Point2 shift, int seed) => toFrame(
      renderScene(
        width: 1280,
        height: 720,
        covers: [
          PlacedCover([
            for (final c in sensorCover) c + shift,
          ], texturedArtwork),
        ],
        background: (x, y) =>
            (255 * shelf((x - shift.x) / 4 + 40, (y - shift.y) / 4 + 40))
                .round(),
        seed: seed,
        noise: 3,
      ),
      rotation: 90,
    );
    final scanner = FrameScanner();
    final sent = scanner
        .analyze(big(const Point2(0, 0), 1), canSend: true)
        .upload!;
    scanner.analyze(big(const Point2(24, 12), 2));
    // The server sees the upright frame: sensor (x, y) is upright
    // (1 - y, x) in normalised coordinates.
    final upright = [
      for (final c in sensorCover)
        sensorToUpright(Point2(c.x / 1280, c.y / 720), 90),
    ];
    final answer = ScanCover(
      release: release('a'),
      corners: [upright[3], upright[0], upright[1], upright[2]],
      method: ScanMethod.geometry,
    );

    expect(scanner.deliver(sent.frameId, [answer]), hasLength(1));
    final shown = scanner.analyze(big(const Point2(48, 24), 3)).covers.single;

    final expected = [for (final c in sensorCover) c + const Point2(48, 24)];
    expect(
      shown.quad.scale(1280, 720).meanCornerDistance(Quad(expected)),
      lessThan(6),
    );
  });
}
