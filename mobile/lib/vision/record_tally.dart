import '../services/frame_scan_api.dart';
import '../services/recognition_api.dart';
import 'geometry.dart';

/// Where a release was seen: the kept frame and the cover's corners,
/// normalised to that frame.
class Sighting {
  const Sighting(this.frame, this.corners);

  final int frame;
  final List<Point2> corners;

  /// Area of the cover inside the frame (the unit square).
  double get area => polygonArea(_clipToFrame(corners));
}

/// [polygon] clipped to the unit square (Sutherland-Hodgman).
List<Point2> _clipToFrame(List<Point2> polygon) {
  var points = polygon;
  for (final (inside, cut)
      in <(bool Function(Point2), Point2 Function(Point2, Point2))>[
        ((p) => p.x >= 0, (a, b) => _at(a, b, (a.x) / (a.x - b.x))),
        ((p) => p.x <= 1, (a, b) => _at(a, b, (a.x - 1) / (a.x - b.x))),
        ((p) => p.y >= 0, (a, b) => _at(a, b, (a.y) / (a.y - b.y))),
        ((p) => p.y <= 1, (a, b) => _at(a, b, (a.y - 1) / (a.y - b.y))),
      ]) {
    if (points.isEmpty) break;
    final out = <Point2>[];
    for (var i = 0; i < points.length; i++) {
      final a = points[i];
      final b = points[(i + 1) % points.length];
      if (inside(a)) {
        out.add(a);
        if (!inside(b)) out.add(cut(a, b));
      } else if (inside(b)) {
        out.add(cut(a, b));
      }
    }
    points = out;
  }
  return points;
}

Point2 _at(Point2 a, Point2 b, double t) =>
    Point2(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t);

class _Seen {
  _Seen(this.sighting, this.cover);

  final Sighting sighting;
  final ScanCover cover;
}

/// Combines `POST /scans` answers for the frames of one video, so each
/// record is listed once (video import).
///
/// Answers may arrive out of order. A `geometry` answer confirms a release
/// on its own; an `appearance` answer needs another sighting of the same
/// release within [voteWindow] frames, as in live scanning.
class RecordTally {
  RecordTally({this.voteWindow = 3});

  final int voteWindow;
  final Map<String, List<_Seen>> _seen = {};
  final Set<String> _confirmed = {};

  /// Records the answer for kept frame [frame]. Returns the releases this
  /// answer confirmed for the first time.
  List<ApiCandidate> add(int frame, List<ScanCover> covers) {
    final confirmed = <ApiCandidate>[];
    for (final cover in covers) {
      final id = cover.release.releaseId;
      final seen = _seen.putIfAbsent(id, () => []);
      seen.add(_Seen(Sighting(frame, cover.corners), cover));
      if (_confirmed.contains(id)) continue;
      final ok =
          cover.method == ScanMethod.geometry ||
          seen.any((s) {
            final gap = (s.sighting.frame - frame).abs();
            return gap > 0 && gap <= voteWindow;
          });
      if (ok) {
        _confirmed.add(id);
        confirmed.add(cover.release);
      }
    }
    return confirmed;
  }

  bool isConfirmed(String releaseId) => _confirmed.contains(releaseId);

  /// The largest sighting of a confirmed release.
  Sighting? best(String releaseId) {
    if (!_confirmed.contains(releaseId)) return null;
    Sighting? best;
    for (final s in _seen[releaseId]!) {
      if (best == null || s.sighting.area > best.area) best = s.sighting;
    }
    return best;
  }

  /// Confirmed covers seen in [frame].
  List<ScanCover> coversIn(int frame) => [
    for (final entry in _seen.entries)
      if (_confirmed.contains(entry.key))
        for (final s in entry.value)
          if (s.sighting.frame == frame) s.cover,
  ];
}
