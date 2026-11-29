import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/optical_flow.dart';
import 'package:jamscan/vision/perspective.dart';

import 'scene.dart';

double maxCornerError(List<Point2> a, List<Point2> b) =>
    [for (var i = 0; i < 4; i++) a[i].distanceTo(b[i])].reduce(math.max);

/// A cover over a shelf that moved by [shift] with it, as when the camera
/// pans.
Pyramid frame(
  List<Point2> corners, {
  Point2 shift = const Point2(0, 0),
  int seed = 1,
}) => Pyramid(
  renderScene(
    width: 320,
    height: 180,
    covers: [PlacedCover(corners, texturedArtwork)],
    background: (x, y) =>
        (255 * shelf(x - shift.x + 50, y - shift.y + 50)).round(),
    seed: seed,
    noise: 3,
  ),
);

void main() {
  final start = [
    const Point2(110, 40),
    const Point2(200, 45),
    const Point2(195, 140),
    const Point2(105, 135),
  ];

  test('follows a cover that slides and tilts between frames', () {
    final moved = [
      for (final (i, c) in start.indexed)
        Point2(c.x + 9.4 + (i == 1 ? 3 : 0), c.y - 6.2 + (i == 2 ? 2 : 0)),
    ];

    final tracked = trackOutline(frame(start), frame(moved, seed: 2), start);

    expect(tracked, isNotNull);
    expect(maxCornerError(tracked!, moved), lessThan(1.5));
  });

  test('follows a move larger than the tracking window', () {
    // Three times the 15 px window: only the coarse levels can see it.
    const shift = Point2(22, 12);
    final moved = [for (final c in start) c + shift];

    final tracked = trackOutline(
      frame(start),
      frame(moved, shift: shift, seed: 2),
      start,
    );

    expect(maxCornerError(tracked!, moved), lessThan(1.5));
  });

  test('gives up when the cover is gone', () {
    final empty = Pyramid(
      renderScene(width: 320, height: 180, covers: const [], seed: 3),
    );

    expect(trackOutline(frame(start), empty, start), isNull);
  });

  test('least-squares homography recovers a known warp from noisy points', () {
    final truth = Homography.fromPoints(square(0, 0, 100), const [
      Point2(10, 5),
      Point2(120, 15),
      Point2(115, 118),
      Point2(3, 100),
    ])!;
    final random = math.Random(4);
    final from = [
      for (var i = 0; i < 40; i++)
        Point2(random.nextDouble() * 100, random.nextDouble() * 100),
    ];
    final to = [
      for (final p in from)
        truth.apply(p) +
            Point2(random.nextDouble() - 0.5, random.nextDouble() - 0.5) * 0.4,
    ];
    // A quarter of the pairs are wrong.
    for (var i = 0; i < 10; i++) {
      to[i] = to[i] + const Point2(25, -30);
    }

    final fit = fitHomographyRansac(from, to)!;

    expect(fit.inliers, 30);
    for (final c in square(0, 0, 100)) {
      expect(fit.homography.apply(c).distanceTo(truth.apply(c)), lessThan(0.5));
    }
  });
}
