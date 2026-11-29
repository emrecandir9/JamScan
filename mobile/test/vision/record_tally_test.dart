import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/record_tally.dart';

ApiCandidate _release(String id) =>
    ApiCandidate(releaseId: id, artist: 'A', title: id, score: 0.9);

List<Point2> _square(double side) => [
  const Point2(0, 0),
  Point2(side, 0),
  Point2(side, side),
  Point2(0, side),
];

ScanCover _geo(String id, {double side = 0.3}) => ScanCover(
  release: _release(id),
  corners: _square(side),
  method: ScanMethod.geometry,
);

ScanCover _app(String id, {double side = 0.3}) => ScanCover(
  release: _release(id),
  corners: _square(side),
  method: ScanMethod.appearance,
);

List<String> _ids(List<ApiCandidate> releases) =>
    releases.map((r) => r.releaseId).toList();

void main() {
  test('a geometry answer confirms at once', () {
    final tally = RecordTally();
    expect(_ids(tally.add(0, [_geo('rumours')])), ['rumours']);
    expect(tally.isConfirmed('rumours'), isTrue);
  });

  test('an appearance answer needs a second nearby frame, in any order', () {
    final tally = RecordTally();
    expect(tally.add(5, [_app('x')]), isEmpty);
    expect(tally.isConfirmed('x'), isFalse);
    expect(_ids(tally.add(3, [_app('x')])), ['x']);
  });

  test('appearance answers far apart do not confirm', () {
    final tally = RecordTally();
    expect(tally.add(1, [_app('x')]), isEmpty);
    expect(tally.add(9, [_app('x')]), isEmpty);
    expect(tally.isConfirmed('x'), isFalse);
  });

  test('a confirmed release is reported once', () {
    final tally = RecordTally();
    tally.add(0, [_geo('rumours')]);
    expect(tally.add(1, [_geo('rumours')]), isEmpty);
  });

  test('best is the largest sighting', () {
    final tally = RecordTally();
    tally.add(0, [_geo('rumours', side: 0.2)]);
    tally.add(4, [_geo('rumours', side: 0.5)]);
    tally.add(6, [_geo('rumours', side: 0.3)]);
    expect(tally.best('rumours')!.frame, 4);
    expect(tally.best('nothing'), isNull);
  });

  test('best includes the appearance sighting that was confirmed later', () {
    final tally = RecordTally();
    tally.add(2, [_app('x', side: 0.6)]);
    tally.add(3, [_app('x', side: 0.2)]);
    expect(tally.best('x')!.frame, 2);
  });

  test('coversIn leaves out unconfirmed covers', () {
    final tally = RecordTally();
    tally.add(2, [_app('x'), _geo('rumours')]);
    expect(tally.coversIn(2).map((c) => c.release.releaseId), ['rumours']);
    tally.add(3, [_app('x')]);
    expect(
      tally.coversIn(2).map((c) => c.release.releaseId),
      unorderedEquals(['rumours', 'x']),
    );
  });

  test('best counts only the part of a cover inside the frame', () {
    final tally = RecordTally();
    // 0.8 wide but mostly outside the frame: 0.2 x 0.8 inside.
    tally.add(0, [
      ScanCover(
        release: _release('x'),
        corners: const [
          Point2(-0.6, 0.1),
          Point2(0.2, 0.1),
          Point2(0.2, 0.9),
          Point2(-0.6, 0.9),
        ],
        method: ScanMethod.geometry,
      ),
    ]);
    // 0.5 x 0.5, all inside.
    tally.add(1, [_geo('x', side: 0.5)]);
    expect(tally.best('x')!.frame, 1);
  });
}
