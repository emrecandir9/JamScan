import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/video_import_session.dart';

import '../support/fake_video_frames.dart';

class _Details implements ReleaseDetailsService {
  _Details({this.fail = false});

  final bool fail;

  @override
  Future<Album> details(ApiCandidate release) async {
    if (fail) throw Exception('offline');
    return albumFromCandidate(
      ApiCandidate(
        releaseId: release.releaseId,
        artist: release.artist,
        title: 'Loaded details',
        score: release.score,
      ),
    );
  }

  @override
  Future<Album> complete(Album album) async => album;
}

const _ms = Duration(milliseconds: 1);

void main() {
  late FakeVideoFrames frames;

  setUp(() => frames = FakeVideoFrames());

  VideoImportSession session(
    ScriptedScanApi api, {
    ReleaseDetailsService? details,
  }) => VideoImportSession(
    frames: frames,
    api: api,
    details: details ?? _Details(),
    wake: frames,
    sampler: fakeSampler(frames),
  );

  test('a video longer than 2 minutes is refused before scanning', () async {
    frames.length = const Duration(minutes: 2, seconds: 1);
    final api = ScriptedScanApi();
    final s = session(api);
    await s.start('v');
    expect(s.phase, VideoImportPhase.tooLong);
    expect(api.calls, 0);
  });

  test('an unreadable video is reported', () async {
    frames.length = null;
    final s = session(ScriptedScanApi());
    await s.start('v');
    expect(s.phase, VideoImportPhase.unreadable);
  });

  test('finds each record once and finishes', () async {
    final api = ScriptedScanApi(
      byWindow: {
        0: [geometryCover('rumours')],
        500: [geometryCover('rumours'), geometryCover('blue')],
      },
    );
    final s = session(api);
    await s.start('v');

    expect(s.phase, VideoImportPhase.done);
    expect(s.records.map((r) => r.releaseId), ['rumours', 'blue']);
    expect(s.progress, 1.0);
    expect(s.frames, hasLength(4));
    expect(s.coversIn(1).map((c) => c.release.releaseId), ['rumours', 'blue']);
    expect(s.problems, isEmpty);
  });

  test('details replace the fallback album', () async {
    final s = session(
      ScriptedScanApi(
        byWindow: {
          0: [geometryCover('rumours')],
        },
      ),
    );
    await s.start('v');
    expect(s.records.single.album.title, 'Loaded details');
    expect(s.records.single.fromVideo, isTrue);
  });

  test('failed details keep the title and artist from the scan', () async {
    final s = session(
      ScriptedScanApi(
        byWindow: {
          0: [geometryCover('rumours', title: 'Rumours')],
        },
      ),
      details: _Details(fail: true),
    );
    await s.start('v');
    expect(s.records.single.album.title, 'Rumours');
    expect(s.records.single.album.artist, 'Artist');
  });

  test('never more than 2 requests in flight', () async {
    frames.length = const Duration(seconds: 5);
    final api = ScriptedScanApi(delay: const Duration(milliseconds: 20));
    await session(api).start('v');
    expect(api.calls, 10);
    expect(api.maxInFlight, 2);
  });

  test('a frame that fails once is retried', () async {
    final api = ScriptedScanApi(
      byWindow: {
        500: [geometryCover('rumours')],
      },
      failures: {500: 1},
    );
    final s = session(api);
    await s.start('v');
    expect(s.problems, isEmpty);
    expect(s.records, hasLength(1));
  });

  test('partial failures become a skipped stretch', () async {
    frames.length = const Duration(seconds: 3);
    final api = ScriptedScanApi(
      byWindow: {
        0: [geometryCover('rumours')],
        2000: [geometryCover('blue')],
      },
      failures: {1000: 2},
    );
    final s = session(api);
    await s.start('v');

    expect(s.phase, VideoImportPhase.done);
    expect(s.records.map((r) => r.releaseId), ['rumours', 'blue']);
    expect(s.problems, hasLength(1));
    final problem = s.problems.single;
    expect(problem.kind, ProblemKind.skipped);
    expect((problem.start, problem.end), (_ms * 1000, _ms * 1500));
  });

  test(
    'stops as unavailable when the service is down from the start',
    () async {
      frames.length = const Duration(seconds: 10);
      final api = ScriptedScanApi(alwaysFail: true);
      final s = session(api);
      await s.start('v');
      expect(s.phase, VideoImportPhase.unavailable);
      expect(s.records, isEmpty);
      expect(api.calls, lessThan(20 * 2));
    },
  );

  test('cancel keeps found records and stops scanning', () async {
    frames.length = const Duration(seconds: 10);
    final api = ScriptedScanApi(
      byWindow: {
        0: [geometryCover('rumours')],
      },
      delay: const Duration(milliseconds: 10),
    );
    final s = session(api);
    s.addListener(() {
      if (s.records.isNotEmpty) s.cancel();
    });
    await s.start('v');
    expect(s.phase, VideoImportPhase.done);
    expect(s.records.map((r) => r.releaseId), ['rumours']);
    expect(api.calls, lessThan(20));
  });

  test('addExtra ignores an album already listed', () async {
    final s = session(
      ScriptedScanApi(
        byWindow: {
          0: [geometryCover(MockCatalog.rumours.id)],
        },
      ),
    );
    await s.start('v');
    expect(s.addExtra(MockCatalog.rumours), isFalse);
    expect(s.addExtra(MockCatalog.blueTrain), isTrue);
    expect(s.records, hasLength(2));
    expect(s.records.last.fromVideo, isFalse);
  });

  test('keeps the screen awake only while running', () async {
    await session(ScriptedScanApi()).start('v');
    expect(frames.wakeCalls, [true, false]);
  });

  test('blurry windows are not sent and become a blurry stretch', () async {
    frames.length = const Duration(seconds: 3);
    final api = ScriptedScanApi();
    final s = VideoImportSession(
      frames: frames,
      api: api,
      details: _Details(),
      sampler: blurrySampler(frames, from: 1000, to: 2500),
    );
    await s.start('v');
    expect(api.calls, 3);
    expect(s.frames.where((f) => f.blurry), hasLength(3));
    expect(s.problems.single.kind, ProblemKind.blurry);
    expect(s.progress, 1.0);
  });
}
