import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../services/frame_scan_api.dart';
import '../services/recognition_api.dart';
import 'camera_frame.dart';
import 'cover_crop.dart';
import 'geometry.dart';
import 'gray_image.dart';
import 'optical_flow.dart';

/// A recognised cover's outline as shown over the preview, normalised to
/// the camera frame in sensor orientation.
class CoverSnapshot {
  const CoverSnapshot({
    required this.id,
    required this.releaseId,
    required this.quad,
    required this.touchesBorder,
  });

  final int id;
  final String releaseId;
  final Quad quad;

  /// Part of the cover is outside the frame.
  final bool touchesBorder;
}

/// A whole frame to send to the server (`POST /scans`).
class FrameUpload {
  const FrameUpload(this.frameId, this.jpeg);

  final int frameId;

  /// Upright JPEG, at most [FrameScanner.uploadSide] pixels on its longer
  /// side.
  final Uint8List jpeg;
}

/// An album the server found, ready for the results list.
class LiveMatch {
  const LiveMatch(this.release, this.jpeg);

  final ApiCandidate release;

  /// The cover cut out of the uploaded frame, upright, for the card.
  final Uint8List jpeg;
}

/// What [FrameScanner.analyze] found in one camera frame.
class ScanStep {
  const ScanStep({required this.covers, required this.elapsedMs, this.upload});

  final List<CoverSnapshot> covers;
  final int elapsedMs;

  /// Set when this frame should be sent to the server.
  final FrameUpload? upload;
}

/// The phone's half of whole-frame recognition (S3-03). Pure Dart, so it
/// can live in a background isolate and be tested without a device.
///
/// - Sends a frame whenever no other request is in flight ([analyze]'s
///   `canSend`), unless it is much blurrier than the frames just before.
///   The server copes with moving frames, so there is no steadiness check:
///   on the shop videos one cut the albums found while panning.
/// - Shows only outlines the server confirmed. When an answer arrives,
///   [deliver] carries its outlines from the frame that was sent to the
///   newest frame with optical flow, through the frames kept since.
/// - Follows each outline from frame to frame, and drops it as soon as
///   the flow loses it or two answers in a row leave it out.
/// - Trusts an appearance-only answer (low-detail covers) once two answers
///   agree.
class FrameScanner {
  FrameScanner({
    this.analysisSide = 320,
    this.uploadSide = 960,
    this.history = 20,
    this.sharpnessShare = 0.4,
    this.voteWindow = 3,
  });

  /// Longer side of the grey frames used for tracking.
  final int analysisSide;

  /// Longer side of the frames sent to the server.
  final int uploadSide;

  /// Frames kept for catching up with a late answer (4 s at 5 frames a
  /// second).
  final int history;

  /// A frame is sent only when it is at least this sharp relative to the
  /// sharpest recent frame.
  final double sharpnessShare;

  /// How many answers apart two appearance answers may be and still
  /// confirm each other.
  final int voteWindow;

  int _nextFrame = 0;
  final List<_Kept> _kept = [];
  CameraFrame? _sent;
  int _sentId = -1;
  final Map<String, _Outline> _outlines = {};
  final Map<String, int> _appearanceVotes = {};
  final Set<String> _reported = {};
  int _nextOutlineId = 1;
  int _answers = 0;

  ScanStep analyze(CameraFrame frame, {bool canSend = false}) {
    final watch = Stopwatch()..start();
    final grey = GrayImage.fromLuma(
      frame.y,
      width: frame.width,
      height: frame.height,
      rowStride: frame.yRowStride,
      maxSide: analysisSide,
    );
    final pyramid = Pyramid(grey);
    final previous = _kept.isEmpty ? null : _kept.last.pyramid;

    final shift = previous == null
        ? const Point2(0, 0)
        : estimateShift(previous, pyramid);
    if (previous != null) {
      _outlines.removeWhere((_, outline) {
        final next = trackOutline(
          previous,
          pyramid,
          outline.corners,
          guess: shift,
        );
        if (next == null || !_inFrame(next, grey)) return true;
        outline.corners = next;
        return false;
      });
    }

    final sharp = sharpness(grey);
    final id = _nextFrame++;
    _kept.add(_Kept(id, pyramid, sharp, shift));
    if (_kept.length > history) _kept.removeAt(0);

    FrameUpload? upload;
    if (canSend && sharp >= sharpnessShare * _recentSharpest()) {
      upload = FrameUpload(id, encodeUprightFrame(frame, side: uploadSide));
      _sent = frame;
      _sentId = id;
    }
    return ScanStep(
      covers: _snapshots(grey),
      elapsedMs: watch.elapsedMilliseconds,
      upload: upload,
    );
  }

  /// The server's answer for the frame [frameId]. Returns albums not
  /// reported before, each with its cover cut out of the sent frame.
  List<LiveMatch> deliver(int frameId, List<ScanCover> covers) {
    final sent = frameId == _sentId ? _sent : null;
    if (sent == null) return const [];
    _answers++;
    final start = _kept.indexWhere((k) => k.id == frameId);
    final confirmed = <String>{};
    final matches = <LiveMatch>[];
    final seen = <String>{};
    for (final cover in covers) {
      final id = cover.release.releaseId;
      // Two copies of one sleeve in a frame: one outline, one vote.
      if (!seen.add(id)) continue;
      if (!isConvexQuad(cover.corners) || !_trusted(cover)) continue;
      confirmed.add(id);
      _outlines[id]?.misses = 0;
      final sensor = [
        for (final p in cover.corners) uprightToSensor(p, sent.rotationDegrees),
      ];
      if (!_reported.contains(id)) {
        final crop = flattenCorners(CameraFrameSource(sent), sensor);
        if (crop == null) continue;
        _reported.add(id);
        matches.add(LiveMatch(cover.release, encodeCrop(crop)));
      }
      if (start < 0) continue;
      final base = _kept[start].pyramid.base;
      List<Point2>? corners = [
        for (final p in sensor) Point2(p.x * base.width, p.y * base.height),
      ];
      for (var i = start; i < _kept.length && corners != null; i++) {
        if (!_inFrame(corners, base)) corners = null;
        if (corners == null || i == _kept.length - 1) break;
        corners = trackOutline(
          _kept[i].pyramid,
          _kept[i + 1].pyramid,
          corners,
          guess: _kept[i + 1].shift,
        );
      }
      if (corners == null) continue;
      final known = _outlines[id];
      _outlines[id] = _Outline(known?.id ?? _nextOutlineId++, id, corners);
    }
    _outlines.removeWhere(
      (id, outline) => !confirmed.contains(id) && ++outline.misses >= 2,
    );
    return matches;
  }

  /// Geometry answers are reliable on their own. An appearance answer
  /// counts once one of the [voteWindow] answers before it agreed, or when
  /// the album was already confirmed; scattered look-alike answers over a
  /// long session never add up.
  bool _trusted(ScanCover cover) {
    final id = cover.release.releaseId;
    if (cover.method == ScanMethod.geometry || _reported.contains(id)) {
      return true;
    }
    final last = _appearanceVotes[id];
    _appearanceVotes[id] = _answers;
    return last != null && _answers - last <= voteWindow;
  }

  void reset() {
    _kept.clear();
    _outlines.clear();
    _appearanceVotes.clear();
    _reported.clear();
    _sent = null;
    _sentId = -1;
  }

  double _recentSharpest() {
    var best = 0.0;
    for (final k in _kept.skip(math.max(0, _kept.length - 10))) {
      best = math.max(best, k.sharpness);
    }
    return best;
  }

  List<CoverSnapshot> _snapshots(GrayImage grey) {
    final w = grey.width.toDouble(), h = grey.height.toDouble();
    return [
      for (final o in _outlines.values)
        CoverSnapshot(
          id: o.id,
          releaseId: o.releaseId,
          quad: Quad([for (final c in o.corners) Point2(c.x / w, c.y / h)]),
          touchesBorder: o.corners.any(
            (c) => c.x < 0 || c.y < 0 || c.x > w || c.y > h,
          ),
        ),
    ];
  }
}

/// At least a fifth of the cover is in the frame. A sleeve held close
/// often hangs over the edge, and the server still finds it.
bool _inFrame(List<Point2> corners, GrayImage frame) {
  final area = polygonArea(corners);
  if (area <= 0) return false;
  final w = frame.width.toDouble(), h = frame.height.toDouble();
  // Sutherland-Hodgman: clip the outline to each side of the frame.
  var poly = corners;
  for (final (inside, cross)
      in <(bool Function(Point2), Point2 Function(Point2, Point2))>[
        ((p) => p.x >= 0, (a, b) => _at(a, b, (a.x) / (a.x - b.x))),
        ((p) => p.x <= w, (a, b) => _at(a, b, (a.x - w) / (a.x - b.x))),
        ((p) => p.y >= 0, (a, b) => _at(a, b, (a.y) / (a.y - b.y))),
        ((p) => p.y <= h, (a, b) => _at(a, b, (a.y - h) / (a.y - b.y))),
      ]) {
    final next = <Point2>[];
    for (var i = 0; i < poly.length; i++) {
      final a = poly[i], b = poly[(i + 1) % poly.length];
      if (inside(a)) next.add(a);
      if (inside(a) != inside(b)) next.add(cross(a, b));
    }
    poly = next;
    if (poly.length < 3) return false;
  }
  return polygonArea(poly) >= 0.2 * area;
}

Point2 _at(Point2 a, Point2 b, double t) => a + (b - a) * t;

class _Kept {
  _Kept(this.id, this.pyramid, this.sharpness, this.shift);

  final int id;
  final Pyramid pyramid;
  final double sharpness;

  /// How far the picture moved since the frame before ([estimateShift]).
  final Point2 shift;
}

class _Outline {
  _Outline(this.id, this.releaseId, this.corners);

  final int id;
  final String releaseId;

  /// Pixels of the newest kept frame, in the artwork's corner order.
  List<Point2> corners;
  int misses = 0;
}

/// [frame] turned upright and scaled so its longer side is at most [side],
/// as JPEG.
Uint8List encodeUprightFrame(CameraFrame frame, {int side = 960}) {
  final turned = frame.rotationDegrees % 180 == 90;
  final uprightWidth = turned ? frame.height : frame.width;
  final uprightHeight = turned ? frame.width : frame.height;
  final scale = math.min(1.0, side / math.max(uprightWidth, uprightHeight));
  final w = math.max(1, (uprightWidth * scale).round());
  final h = math.max(1, (uprightHeight * scale).round());
  final out = img.Image(width: w, height: h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final p = uprightToSensor(
        Point2((x + 0.5) / w, (y + 0.5) / h),
        frame.rotationDegrees,
      );
      final sx = (p.x * frame.width).floor().clamp(0, frame.width - 1);
      final sy = (p.y * frame.height).floor().clamp(0, frame.height - 1);
      final (r, g, b) = frame.rgbAt(sx, sy);
      out.setPixelRgb(x, y, r, g, b);
    }
  }
  return img.encodeJpg(out, quality: 85);
}
