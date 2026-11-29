import 'dart:math' as math;
import 'dart:typed_data';

import 'geometry.dart';
import 'gray_image.dart';
import 'perspective.dart';

/// A grey frame and its halved copies, for coarse-to-fine optical flow.
class Pyramid {
  Pyramid(GrayImage base, {int levels = 4}) : levels = [base] {
    while (this.levels.length < levels) {
      final last = this.levels.last;
      if (last.width < 16 || last.height < 16) break;
      this.levels.add(_half(last));
    }
  }

  final List<GrayImage> levels;

  GrayImage get base => levels.first;

  static GrayImage _half(GrayImage image) {
    final w = image.width ~/ 2;
    final h = image.height ~/ 2;
    final out = Uint8List(w * h);
    final p = image.pixels;
    for (var y = 0; y < h; y++) {
      final r0 = 2 * y * image.width;
      final r1 = r0 + image.width;
      for (var x = 0; x < w; x++) {
        final c = 2 * x;
        out[y * w + x] =
            (p[r0 + c] + p[r0 + c + 1] + p[r1 + c] + p[r1 + c + 1] + 2) >> 2;
      }
    }
    return GrayImage(w, h, out);
  }
}

/// Up to [count] well-textured points (Shi-Tomasi corners) inside
/// [polygon], at least [minDistance] pixels apart. `null` polygon means the
/// whole image.
List<Point2> goodFeatures(
  GrayImage image, {
  List<Point2>? polygon,
  int count = 60,
  double minDistance = 4,
  double quality = 0.01,
}) {
  var x0 = 2, y0 = 2, x1 = image.width - 3, y1 = image.height - 3;
  if (polygon != null) {
    x0 = math.max(x0, polygon.map((p) => p.x).reduce(math.min).floor());
    y0 = math.max(y0, polygon.map((p) => p.y).reduce(math.min).floor());
    x1 = math.min(x1, polygon.map((p) => p.x).reduce(math.max).ceil());
    y1 = math.min(y1, polygon.map((p) => p.y).reduce(math.max).ceil());
  }
  if (x1 <= x0 || y1 <= y0) return const [];
  final w = image.width;
  final px = image.pixels;
  // Gradients, then the smaller eigenvalue of their 3 x 3 structure tensor.
  final bw = x1 - x0 + 3;
  final bh = y1 - y0 + 3;
  final gxx = Float64List(bw * bh);
  final gxy = Float64List(bw * bh);
  final gyy = Float64List(bw * bh);
  for (var y = 0; y < bh; y++) {
    final iy = y0 - 1 + y;
    for (var x = 0; x < bw; x++) {
      final ix = x0 - 1 + x;
      final gx = (px[iy * w + ix + 1] - px[iy * w + ix - 1]).toDouble();
      final gy = (px[(iy + 1) * w + ix] - px[(iy - 1) * w + ix]).toDouble();
      gxx[y * bw + x] = gx * gx;
      gxy[y * bw + x] = gx * gy;
      gyy[y * bw + x] = gy * gy;
    }
  }
  final scores = <(double, int, int)>[];
  var best = 0.0;
  for (var y = 1; y < bh - 1; y++) {
    for (var x = 1; x < bw - 1; x++) {
      final ix = x0 - 1 + x;
      final iy = y0 - 1 + y;
      if (polygon != null &&
          !pointInPolygon(Point2(ix + 0.5, iy + 0.5), polygon)) {
        continue;
      }
      var a = 0.0, b = 0.0, c = 0.0;
      for (var dy = -1; dy <= 1; dy++) {
        final row = (y + dy) * bw + x;
        for (var dx = -1; dx <= 1; dx++) {
          a += gxx[row + dx];
          b += gxy[row + dx];
          c += gyy[row + dx];
        }
      }
      final eig =
          (a + c) / 2 - math.sqrt(((a - c) / 2) * ((a - c) / 2) + b * b);
      if (eig <= 0) continue;
      if (eig > best) best = eig;
      scores.add((eig, ix, iy));
    }
  }
  scores.sort((p, q) => q.$1.compareTo(p.$1));
  final picked = <Point2>[];
  final cell = math.max(1.0, minDistance);
  final grid = <int, List<Point2>>{};
  final columns = (w / cell).ceil() + 1;
  for (final (score, x, y) in scores) {
    if (score < quality * best || picked.length >= count) break;
    final p = Point2(x.toDouble(), y.toDouble());
    final gx = (x / cell).floor();
    final gy = (y / cell).floor();
    var near = false;
    for (var dy = -1; dy <= 1 && !near; dy++) {
      for (var dx = -1; dx <= 1 && !near; dx++) {
        for (final q
            in grid[(gy + dy) * columns + gx + dx] ?? const <Point2>[]) {
          if (q.distanceTo(p) < minDistance) {
            near = true;
            break;
          }
        }
      }
    }
    if (near) continue;
    picked.add(p);
    (grid[gy * columns + gx] ??= []).add(p);
  }
  return picked;
}

/// Pyramidal Lucas-Kanade: where each of [points] in [from] moved to in
/// [to], starting from the guess that everything moved by [guess]. A lost
/// point is `null`.
List<Point2?> trackPoints(
  Pyramid from,
  Pyramid to,
  List<Point2> points, {
  Point2 guess = const Point2(0, 0),
  int halfWindow = 7,
  int iterations = 10,
}) {
  final levels = math.min(from.levels.length, to.levels.length);
  return [
    for (final p in points)
      _trackPoint(from, to, p, guess, levels, halfWindow, iterations),
  ];
}

Point2? _trackPoint(
  Pyramid from,
  Pyramid to,
  Point2 point,
  Point2 guess,
  int levels,
  int half,
  int iterations,
) {
  final top = 1.0 / (1 << (levels - 1));
  var gx = guess.x * top, gy = guess.y * top;
  final side = 2 * half + 1;
  final size = side * side;
  // The template with a one-pixel margin, for its gradients.
  final padded = Float64List((side + 2) * (side + 2));
  final template = Float64List(size);
  final ix = Float64List(size);
  final iy = Float64List(size);
  final current = Float64List(size);
  for (var level = levels - 1; level >= 0; level--) {
    final scale = 1.0 / (1 << level);
    final a = from.levels[level];
    final b = to.levels[level];
    final px = point.x * scale;
    final py = point.y * scale;
    _window(a, px, py, half + 1, padded);
    var gxx = 0.0, gxy = 0.0, gyy = 0.0;
    var k = 0;
    for (var y = 1; y <= side; y++) {
      final row = y * (side + 2);
      for (var x = 1; x <= side; x++) {
        final i = row + x;
        template[k] = padded[i];
        final gradX = (padded[i + 1] - padded[i - 1]) / 2;
        final gradY = (padded[i + side + 2] - padded[i - side - 2]) / 2;
        ix[k] = gradX;
        iy[k] = gradY;
        gxx += gradX * gradX;
        gxy += gradX * gradY;
        gyy += gradY * gradY;
        k++;
      }
    }
    final det = gxx * gyy - gxy * gxy;
    final minEig =
        (gxx + gyy) / 2 -
        math.sqrt(((gxx - gyy) / 2) * ((gxx - gyy) / 2) + gxy * gxy);
    if (det.abs() < 1e-9 || minEig / size < 1e-2) {
      // Too little texture at this scale: keep the guess, try finer.
      if (level == 0) return null;
      gx *= 2;
      gy *= 2;
      continue;
    }
    var vx = 0.0, vy = 0.0;
    for (var it = 0; it < iterations; it++) {
      final cx = px + gx + vx, cy = py + gy + vy;
      if (cx < 0 || cy < 0 || cx > b.width - 1 || cy > b.height - 1) {
        return null;
      }
      _window(b, cx, cy, half, current);
      var bx = 0.0, by = 0.0;
      for (k = 0; k < size; k++) {
        final diff = template[k] - current[k];
        bx += diff * ix[k];
        by += diff * iy[k];
      }
      final ux = (gyy * bx - gxy * by) / det;
      final uy = (gxx * by - gxy * bx) / det;
      vx += ux;
      vy += uy;
      if (ux * ux + uy * uy < 0.0009) break;
    }
    gx += vx;
    gy += vy;
    if (level > 0) {
      gx *= 2;
      gy *= 2;
    }
  }
  final result = Point2(point.x + gx, point.y + gy);
  final base = to.base;
  if (result.x < 0 ||
      result.y < 0 ||
      result.x >= base.width ||
      result.y >= base.height) {
    return null;
  }
  return result;
}

/// Bilinear samples of [image] on the (2r+1) x (2r+1) grid centred on
/// (cx, cy), written row by row into [out]. Every sample has the same
/// sub-pixel offset, so the weights are worked out once. Positions outside
/// the image repeat its border, so a window may hang over the edge of a
/// small pyramid level.
void _window(GrayImage image, double cx, double cy, int r, Float64List out) {
  final x0 = cx.floor(), y0 = cy.floor();
  final fx = cx - x0, fy = cy - y0;
  final w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy);
  final w01 = (1 - fx) * fy, w11 = fx * fy;
  final w = image.width, h = image.height, p = image.pixels;
  final inside = x0 - r >= 0 && y0 - r >= 0 && x0 + r + 1 < w && y0 + r + 1 < h;
  var k = 0;
  for (var dy = -r; dy <= r; dy++) {
    if (inside) {
      final top = (y0 + dy) * w + x0;
      final bottom = top + w;
      for (var dx = -r; dx <= r; dx++) {
        out[k++] =
            w00 * p[top + dx] +
            w10 * p[top + dx + 1] +
            w01 * p[bottom + dx] +
            w11 * p[bottom + dx + 1];
      }
    } else {
      final ya = (y0 + dy).clamp(0, h - 1) * w;
      final yb = (y0 + dy + 1).clamp(0, h - 1) * w;
      for (var dx = -r; dx <= r; dx++) {
        final xa = (x0 + dx).clamp(0, w - 1);
        final xb = (x0 + dx + 1).clamp(0, w - 1);
        out[k++] =
            w00 * p[ya + xa] +
            w10 * p[ya + xb] +
            w01 * p[yb + xa] +
            w11 * p[yb + xb];
      }
    }
  }
}

/// A homography fitted to point pairs with RANSAC, and how many pairs
/// agree with it.
class RobustFit {
  const RobustFit(this.homography, this.inliers);

  final Homography homography;
  final int inliers;
}

/// Fits a homography to [from] -> [to] pairs while ignoring outliers
/// (pairs more than [threshold] pixels off). Deterministic: the samples
/// come from a fixed seed.
RobustFit? fitHomographyRansac(
  List<Point2> from,
  List<Point2> to, {
  double threshold = 2,
  int iterations = 120,
}) {
  final n = from.length;
  if (n < 4) return null;
  final random = math.Random(n);
  final limit = threshold * threshold;
  List<int> inliersOf(Homography h) => [
    for (var i = 0; i < n; i++)
      if (_squaredError(h, from[i], to[i]) <= limit) i,
  ];
  var best = <int>[];
  for (var it = 0; it < iterations; it++) {
    final pick = <int>{};
    while (pick.length < 4) {
      pick.add(random.nextInt(n));
    }
    final idx = pick.toList();
    final h = Homography.fromPoints(
      [for (final i in idx) from[i]],
      [for (final i in idx) to[i]],
    );
    if (h == null) continue;
    final inliers = inliersOf(h);
    if (inliers.length > best.length) best = inliers;
    if (best.length == n) break;
  }
  if (best.length < 4) return null;
  // Refit on all inliers, once more on the refined inliers.
  var h = Homography.fit(
    [for (final i in best) from[i]],
    [for (final i in best) to[i]],
  );
  if (h == null) return null;
  final refined = inliersOf(h);
  if (refined.length >= best.length) {
    h =
        Homography.fit(
          [for (final i in refined) from[i]],
          [for (final i in refined) to[i]],
        ) ??
        h;
  }
  return RobustFit(h, inliersOf(h).length);
}

double _squaredError(Homography h, Point2 a, Point2 b) {
  final p = h.apply(a);
  final dx = p.x - b.x, dy = p.y - b.y;
  final e = dx * dx + dy * dy;
  return e.isNaN ? double.infinity : e;
}

/// Carries a cover outline from one frame to the next.
///
/// Returns the moved [corners] (pixels of the frames, same order), or
/// `null` when the cover can no longer be followed: too few points tracked,
/// points that disagree, or an outline that stops looking like a cover.
List<Point2>? trackOutline(
  Pyramid from,
  Pyramid to,
  List<Point2> corners, {
  Point2 guess = const Point2(0, 0),
  int features = 60,
  int minInliers = 8,
}) {
  final start = goodFeatures(from.base, polygon: corners, count: features);
  if (start.length < minInliers) return null;
  final moved = trackPoints(from, to, start, guess: guess);
  final a = <Point2>[], b = <Point2>[];
  for (var i = 0; i < start.length; i++) {
    final m = moved[i];
    if (m == null) continue;
    a.add(start[i]);
    b.add(m);
  }
  if (a.length < minInliers) return null;
  final fit = fitHomographyRansac(a, b);
  if (fit == null || fit.inliers < minInliers || fit.inliers < 0.5 * a.length) {
    return null;
  }
  final next = [for (final c in corners) fit.homography.apply(c)];
  if (next.any((p) => !p.x.isFinite || !p.y.isFinite)) return null;
  if (!isConvexQuad(next)) return null;
  final ratio = polygonArea(next) / math.max(1e-9, polygonArea(corners));
  if (ratio < 0.6 || ratio > 1.6) return null;
  return next;
}

/// Whether the four points, in this order, form a convex quadrilateral
/// with no three of them in a line.
bool isConvexQuad(List<Point2> p) {
  var sign = 0;
  for (var i = 0; i < 4; i++) {
    final a = p[i], b = p[(i + 1) % 4], c = p[(i + 2) % 4];
    final cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
    if (cross.abs() < 1e-9) return false;
    final s = cross > 0 ? 1 : -1;
    if (sign == 0) {
      sign = s;
    } else if (s != sign) {
      return false;
    }
  }
  return true;
}

/// How far the whole picture moved from [from] to [to], in base-level
/// pixels: the shift with the smallest mean difference on a coarse level,
/// searched up to [reach] of the frame's longer side each way. Gives the
/// optical flow a starting point when the camera pans faster than it can
/// follow on its own.
Point2 estimateShift(Pyramid from, Pyramid to, {double reach = 0.2}) {
  // The coarsest level at least 60 pixels across.
  var level = math.min(from.levels.length, to.levels.length) - 1;
  while (level > 0 &&
      math.max(from.levels[level].width, from.levels[level].height) < 60) {
    level--;
  }
  final a = from.levels[level], b = to.levels[level];
  final w = a.width, h = a.height;
  final limit = math.max(1, (reach * math.max(w, h)).round());
  var best = double.infinity;
  var bestDx = 0, bestDy = 0;
  for (var dy = -limit; dy <= limit; dy++) {
    for (var dx = -limit; dx <= limit; dx++) {
      final x0 = math.max(0, -dx), x1 = math.min(w, w - dx);
      final y0 = math.max(0, -dy), y1 = math.min(h, h - dy);
      // At least half the picture must overlap.
      if ((x1 - x0) * (y1 - y0) < w * h / 2) continue;
      var sum = 0;
      for (var y = y0; y < y1; y++) {
        final ra = y * w, rb = (y + dy) * w + dx;
        for (var x = x0; x < x1; x++) {
          sum += (a.pixels[ra + x] - b.pixels[rb + x]).abs();
        }
      }
      final cost = sum / ((x1 - x0) * (y1 - y0));
      if (cost < best) {
        best = cost;
        bestDx = dx;
        bestDy = dy;
      }
    }
  }
  final scale = (1 << level).toDouble();
  return Point2(bestDx * scale, bestDy * scale);
}

/// Variance of the Laplacian over the whole image: higher is sharper.
double sharpness(GrayImage image) {
  final w = image.width, h = image.height, p = image.pixels;
  var sum = 0.0, squares = 0.0;
  var count = 0;
  for (var y = 1; y < h - 1; y++) {
    for (var x = 1; x < w - 1; x++) {
      final i = y * w + x;
      final lap = (p[i - 1] + p[i + 1] + p[i - w] + p[i + w] - 4 * p[i])
          .toDouble();
      sum += lap;
      squares += lap * lap;
      count++;
    }
  }
  if (count == 0) return 0;
  final mean = sum / count;
  return squares / count - mean * mean;
}
