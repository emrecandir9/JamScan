import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/recognition_session.dart';

import '../support/fake_recognition_api.dart';

/// Lets the session's pending steps run. Zero-length timers fire in the
/// order they were created, so these run after the session's own ones; a
/// timer with a real delay would not be ordered reliably under load.
Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late FakeRecognitionApi api;
  late RecognitionSession session;

  setUp(() {
    api = FakeRecognitionApi();
    session = RecognitionSession(api: api);
  });

  tearDown(() => session.dispose());

  test('runs at most three jobs and queues the rest', () async {
    final jobs = [for (var i = 0; i < 5; i++) session.addManual(bytes(i))];
    await settle();

    expect(api.calls, 3);
    expect(session.activeCount, 3);
    expect(jobs.map((j) => j.state), [
      JobState.identifying,
      JobState.identifying,
      JobState.identifying,
      JobState.queued,
      JobState.queued,
    ]);

    api.answer(matchOf('a'));
    await settle();

    expect(jobs[0].state, JobState.done);
    expect(jobs[3].state, JobState.identifying);
    expect(jobs[4].state, JobState.queued);
    expect(session.activeCount, 3);
  });

  test('goes through identifying and retrieving details to done', () async {
    final states = <JobState>[];
    final job = session.addManual(bytes(0));
    session.addListener(() => states.add(job.state));
    await settle();

    api.answer(matchOf('12643712'));
    final finished = await job.finished;

    expect(
      states.toSet(),
      containsAll([
        JobState.identifying,
        JobState.retrievingDetails,
        JobState.done,
      ]),
    );
    expect(finished.album!.id, '12643712');
    expect(finished.album!.title, 'Album 12643712');
    expect(session.activeCount, 0);
  });

  test('uncertain results wait for the user to choose', () async {
    final job = session.addManual(bytes(0));
    await settle();

    api.answer(
      ApiRecognition(ApiDecision.needsReview, [
        candidate('1', score: 0.7),
        candidate('2', score: 0.68),
      ]),
    );
    await job.finished;
    expect(job.state, JobState.needsReview);
    expect(job.candidates, hasLength(2));
    expect(session.activeCount, 0);

    final album = await session.resolve(job, job.candidates[1]);

    expect(album.id, '2');
    expect(job.state, JobState.done);
  });

  test('failures are reported and free the slot', () async {
    final noMatch = session.addManual(bytes(0));
    final blurry = session.addManual(bytes(1));
    final offline = session.addManual(bytes(2));
    await settle();

    api
      ..answer(const ApiRecognition(ApiDecision.noMatch, []))
      ..answer(const ApiRecognition(ApiDecision.poorQuality, []))
      ..fail();
    await Future.wait([noMatch.finished, blurry.finished, offline.finished]);

    expect(noMatch.failure, JobFailure.notRecognised);
    expect(blurry.failure, JobFailure.poorQuality);
    expect(offline.failure, JobFailure.unavailable);
    expect(session.activeCount, 0);
  });

  test('a live match is listed as found, without a request', () async {
    final job = session.addLiveMatch(bytes(0), candidate('42'))!;
    expect(job.state, JobState.retrievingDetails);

    await job.finished;

    expect(job.state, JobState.done);
    expect(job.album!.id, '42');
    expect(job.jpeg, bytes(0));
    expect(api.calls, 0);
    expect(session.liveJobs, [job]);
  });

  test('an album found again is listed once', () async {
    final first = session.addLiveMatch(bytes(0), candidate('42'));
    final again = session.addLiveMatch(bytes(1), candidate('42'));
    final other = session.addLiveMatch(bytes(2), candidate('7'));
    await settle();

    expect(first, isNotNull);
    expect(again, isNull);
    expect(session.liveJobs, [first, other]);
  });

  test(
    'a dismissed album is not listed again until the session ends',
    () async {
      final job = session.addLiveMatch(bytes(0), candidate('42'))!;
      await job.finished;

      session.dismiss(job);

      expect(session.liveJobs, isEmpty);
      expect(session.addLiveMatch(bytes(1), candidate('42')), isNull);
      session.clearFinished();
      expect(session.addLiveMatch(bytes(2), candidate('42')), isNotNull);
    },
  );

  test('live matches loading details take no recognition slot', () async {
    final slow = _SlowDetails();
    final session = RecognitionSession(api: api, details: slow);
    addTearDown(session.dispose);
    for (var i = 0; i < 4; i++) {
      session.addLiveMatch(bytes(i), candidate('$i'));
    }

    final photo = session.addManual(bytes(9));
    await settle();

    expect(photo.state, JobState.identifying);
    expect(session.activeCount, 1);
    for (final c in slow.pending) {
      c.complete(albumFromCandidate(candidate('x')));
    }
  });

  test('running jobs cannot be dismissed or cleared', () async {
    final done = session.addManual(bytes(0));
    await settle();
    api.answer(matchOf('1'));
    await done.finished;
    final running = session.addManual(bytes(1));
    await settle();

    session
      ..dismiss(running)
      ..clearFinished();

    expect(session.jobs, [running]);
  });
}

/// Album details that arrive only when the test completes them.
class _SlowDetails implements ReleaseDetailsService {
  final List<Completer<Album>> pending = [];

  @override
  Future<Album> details(ApiCandidate release) {
    final completer = Completer<Album>();
    pending.add(completer);
    return completer.future;
  }

  @override
  Future<Album> complete(Album album) async => album;
}
