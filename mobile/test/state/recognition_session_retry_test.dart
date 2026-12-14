import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/recognition_session.dart';

import '../support/fake_recognition_api.dart';

/// Allows pending recognition session steps to execute.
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

  // ============================================================
  // Typed recognition failures
  // ============================================================

  group('S3-08 typed recognition failures', () {
    test('connection failure preserves its error category', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'connection refused',
          kind: RecognitionErrorKind.connection,
        ),
      );

      await job.finished;

      expect(job.state, JobState.failed);
      expect(job.failure, JobFailure.unavailable);
      expect(job.error?.kind, RecognitionErrorKind.connection);
      expect(job.failureTitle, 'Connection unavailable');
      expect(job.canRetry, isTrue);
      expect(session.activeCount, 0);
    });

    test('timeout is preserved and retryable', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'timeout',
          kind: RecognitionErrorKind.timeout,
        ),
      );

      await job.finished;

      expect(job.state, JobState.failed);
      expect(job.error?.kind, RecognitionErrorKind.timeout);
      expect(job.canRetry, isTrue);
      expect(session.activeCount, 0);
    });

    test('invalid image cannot be retried', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionException(
          kind: RecognitionErrorKind.invalidImage,
          message: 'Invalid image',
        ),
      );

      await job.finished;

      expect(job.state, JobState.failed);
      expect(job.error?.kind, RecognitionErrorKind.invalidImage);
      expect(job.isRetryable, isFalse);
      expect(job.canRetry, isFalse);
      expect(session.retry(job), isFalse);
      expect(api.calls, 1);
      expect(session.activeCount, 0);
    });

    test('genuine no match is not a technical failure', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.answer(const ApiRecognition(ApiDecision.noMatch, []));

      await job.finished;

      expect(job.failure, JobFailure.notRecognised);
      expect(job.error, isNull);
      expect(job.isRetryable, isFalse);
      expect(session.retry(job), isFalse);
    });

    test('poor quality is not a technical failure', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.answer(const ApiRecognition(ApiDecision.poorQuality, []));

      await job.finished;

      expect(job.failure, JobFailure.poorQuality);
      expect(job.error, isNull);
      expect(session.retry(job), isFalse);
    });
  });

  // ============================================================
  // Retry lifecycle
  // ============================================================

  group('S3-08 retry lifecycle', () {
    test('retry preserves job ID, image and quality setting', () async {
      final original = bytes(7);

      final job = session.addManual(original, skipQualityCheck: true);

      final id = job.id;

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'offline',
          kind: RecognitionErrorKind.connection,
        ),
      );

      await job.finished;

      // External modifications must not alter the original job image.
      original[0] = 99;
      job.jpeg[0] = 88;

      expect(session.retry(job), isTrue);
      expect(job.attempt, 2);
      expect(job.id, id);

      await settle();

      expect(api.calls, 2);
      expect(api.received[0], orderedEquals(bytes(7)));
      expect(api.received[1], orderedEquals(bytes(7)));
      expect(api.skipFlags, [true, true]);

      api.answer(matchOf('42'));

      await job.finished;

      expect(job.state, JobState.done);
      expect(job.album!.id, '42');
      expect(job.error, isNull);
      expect(job.failure, isNull);
      expect(session.jobs, [job]);
      expect(session.activeCount, 0);
    });

    test('retry creates a fresh completion future', () async {
      final job = session.addManual(bytes(0));

      final firstAttempt = job.finished;

      await settle();

      api.fail();

      await firstAttempt;

      expect(session.retry(job), isTrue);

      final secondAttempt = job.finished;

      expect(identical(firstAttempt, secondAttempt), isFalse);

      var secondCompleted = false;

      unawaited(
        secondAttempt.then<void>((_) {
          secondCompleted = true;
        }),
      );

      await settle();

      expect(secondCompleted, isFalse);

      api.answer(matchOf('42'));

      await secondAttempt;

      expect(secondCompleted, isTrue);
      expect(job.state, JobState.done);
    });

    test('duplicate retry requests are rejected', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail();

      await job.finished;

      expect(session.retry(job), isTrue);
      expect(session.retry(job), isFalse);
      expect(session.retry(job), isFalse);

      await settle();

      expect(api.calls, 2);
      expect(session.jobs, hasLength(1));

      api.answer(matchOf('42'));

      await job.finished;

      expect(session.retry(job), isFalse);
      expect(api.calls, 2);
    });

    test('repeated failures allow subsequent retries', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'offline',
          kind: RecognitionErrorKind.connection,
        ),
      );

      await job.finished;

      expect(session.retry(job), isTrue);

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'timeout',
          kind: RecognitionErrorKind.timeout,
        ),
      );

      await job.finished;

      expect(job.attempt, 2);
      expect(job.error?.kind, RecognitionErrorKind.timeout);
      expect(job.canRetry, isTrue);

      expect(session.retry(job), isTrue);

      await settle();

      api.answer(matchOf('42'));

      await job.finished;

      expect(job.attempt, 3);
      expect(job.state, JobState.done);
      expect(job.album!.id, '42');
      expect(api.calls, 3);
      expect(session.jobs, hasLength(1));
      expect(session.activeCount, 0);
    });

    test('a successful job cannot be retried', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.answer(matchOf('42'));

      await job.finished;

      expect(session.retry(job), isFalse);
      expect(api.calls, 1);
    });

    test('dismissed jobs cannot be retried', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail();

      await job.finished;

      session.dismiss(job);

      expect(session.retry(job), isFalse);
      expect(session.jobs, isEmpty);
      expect(api.calls, 1);
    });

    test('jobs belonging to another session cannot be retried', () async {
      final otherSession = RecognitionSession(api: api);
      addTearDown(otherSession.dispose);

      final job = otherSession.addManual(bytes(0));

      await settle();

      api.fail();

      await job.finished;

      expect(job.canRetry, isTrue);
      expect(session.retry(job), isFalse);
      expect(session.jobs, isEmpty);
    });
  });

  // ============================================================
  // Queue and concurrency reliability
  // ============================================================

  group('S3-08 queue reliability', () {
    test('a failed attempt releases its slot to the next job', () async {
      final jobs = [for (var i = 0; i < 4; i++) session.addManual(bytes(i))];

      await settle();

      expect(api.calls, 3);
      expect(session.activeCount, 3);
      expect(jobs[3].state, JobState.queued);

      api.fail();

      await jobs[0].finished;
      await settle();

      expect(jobs[0].state, JobState.failed);
      expect(jobs[3].state, JobState.identifying);
      expect(api.calls, 4);
      expect(session.activeCount, 3);
    });

    test('all failed attempts release every processing slot', () async {
      final jobs = [for (var i = 0; i < 3; i++) session.addManual(bytes(i))];

      await settle();

      api
        ..fail()
        ..fail()
        ..fail();

      await Future.wait(jobs.map((job) => job.finished));

      expect(session.activeCount, 0);
      expect(session.queuedCount, 0);

      expect(jobs.every((job) => job.state == JobState.failed), isTrue);

      final next = session.addManual(bytes(9));

      await settle();

      expect(next.state, JobState.identifying);
      expect(session.activeCount, 1);
    });

    test('retry respects the maximum active job count', () async {
      final failed = session.addManual(bytes(0));

      await settle();

      api.fail();

      await failed.finished;

      final running = [
        for (var i = 1; i <= 3; i++) session.addManual(bytes(i)),
      ];

      await settle();

      expect(session.activeCount, 3);
      expect(api.calls, 4);

      expect(session.retry(failed), isTrue);
      expect(failed.state, JobState.queued);
      expect(session.retry(failed), isFalse);

      expect(session.activeCount, 3);
      expect(session.queuedCount, 1);

      api.answer(matchOf('running'));

      await running.first.finished;
      await settle();

      expect(failed.state, JobState.identifying);
      expect(session.activeCount, 3);
      expect(api.calls, 5);
    });

    test('retry waits behind jobs already queued', () async {
      final failed = session.addManual(bytes(0));

      await settle();

      api.fail();

      await failed.finished;

      final jobs = [for (var i = 1; i <= 4; i++) session.addManual(bytes(i))];

      await settle();

      expect(jobs.last.state, JobState.queued);
      expect(session.retry(failed), isTrue);
      expect(session.queuedCount, 2);

      api.answer(matchOf('first'));

      await settle();

      expect(jobs.last.state, JobState.identifying);
      expect(failed.state, JobState.queued);

      api.answer(matchOf('second'));

      await settle();

      expect(failed.state, JobState.identifying);
      expect(session.activeCount, 3);
    });

    test('unexpected exceptions do not block queued jobs', () async {
      final jobs = [for (var i = 0; i < 4; i++) session.addManual(bytes(i))];

      await settle();

      api.fail(Exception('Unexpected processing exception'));

      await jobs.first.finished;
      await settle();

      expect(jobs.first.state, JobState.failed);
      expect(jobs.first.error?.kind, RecognitionErrorKind.unknown);

      expect(jobs.last.state, JobState.identifying);
      expect(session.activeCount, 3);
    });

    test('malformed match responses release processing slots', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.answer(const ApiRecognition(ApiDecision.match, []));

      await job.finished;

      expect(job.state, JobState.failed);
      expect(job.error?.kind, RecognitionErrorKind.invalidResponse);

      expect(session.activeCount, 0);
      expect(job.canRetry, isTrue);
    });

    test('unexpected Dart errors also release processing slots', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(StateError('Unexpected processing state'));

      await job.finished;

      expect(job.state, JobState.failed);
      expect(job.error?.kind, RecognitionErrorKind.unknown);

      expect(session.activeCount, 0);
    });
  });

  // ============================================================
  // Rate-limit handling
  // ============================================================

  group('S3-08 rate-limit handling', () {
    test('Retry-After prevents an immediate retry', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'rate limited',
          kind: RecognitionErrorKind.rateLimited,
          statusCode: 429,
          retryAfter: Duration(minutes: 1),
        ),
      );

      await job.finished;

      expect(job.isRetryable, isTrue);
      expect(job.retryNotBefore, isNotNull);
      expect(job.canRetry, isFalse);

      expect(session.retry(job), isFalse);
      expect(session.activeCount, 0);
      expect(api.calls, 1);
    });

    test('zero Retry-After allows an immediate retry', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'rate limited',
          kind: RecognitionErrorKind.rateLimited,
          statusCode: 429,
          retryAfter: Duration.zero,
        ),
      );

      await job.finished;

      expect(job.canRetry, isTrue);
      expect(session.retry(job), isTrue);

      await settle();

      api.answer(matchOf('42'));

      await job.finished;

      expect(job.state, JobState.done);
      expect(api.calls, 2);
    });

    test('rate limit without a header uses a fallback delay', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail(
        const RecognitionUnavailableException(
          'rate limited',
          kind: RecognitionErrorKind.rateLimited,
          statusCode: 429,
        ),
      );

      await job.finished;

      expect(job.retryNotBefore, isNotNull);
      expect(job.canRetry, isFalse);
      expect(session.retry(job), isFalse);
    });
  });

  // ============================================================
  // Metadata and session lifecycle
  // ============================================================

  group('S3-08 lifecycle compatibility', () {
    test('metadata failure preserves the identified album', () async {
      final localSession = RecognitionSession(
        api: api,
        details: _FailingDetails(),
      );

      addTearDown(localSession.dispose);

      final job = localSession.addManual(bytes(0));

      await settle();

      api.answer(matchOf('42'));

      await job.finished;

      expect(job.state, JobState.done);
      expect(job.album!.id, '42');
      expect(job.error, isNull);
      expect(localSession.activeCount, 0);
    });

    test('candidate selection remains available after a retry', () async {
      final job = session.addManual(bytes(0));

      await settle();

      api.fail();

      await job.finished;

      expect(session.retry(job), isTrue);

      await settle();

      api.answer(
        ApiRecognition(ApiDecision.needsReview, [
          candidate('1'),
          candidate('2'),
        ]),
      );

      await job.finished;

      expect(job.state, JobState.needsReview);
      expect(job.candidates, hasLength(2));
      expect(session.activeCount, 0);

      final album = await session.resolve(job, job.candidates.last);

      expect(album.id, '2');
      expect(job.state, JobState.done);
    });

    test('disposing completes pending job futures safely', () async {
      final localSession = RecognitionSession(api: api, maxActive: 1);

      final running = localSession.addManual(bytes(0));
      final queued = localSession.addManual(bytes(1));

      await settle();

      expect(api.calls, 1);
      expect(queued.state, JobState.queued);

      localSession.dispose();

      await Future.wait([running.finished, queued.finished]);

      expect(running.state, JobState.failed);
      expect(queued.state, JobState.failed);
      expect(localSession.activeCount, 0);
      expect(localSession.retry(running), isFalse);

      // Simulate a response arriving after session disposal.
      api.answer(matchOf('late'));

      await settle();

      expect(running.state, JobState.failed);
      expect(queued.state, JobState.failed);
      expect(api.calls, 1);
      expect(localSession.activeCount, 0);
    });

    test('dismissing a queued job completes its future', () async {
      final localSession = RecognitionSession(api: api, maxActive: 1);

      addTearDown(localSession.dispose);

      final running = localSession.addManual(bytes(0));
      final queued = localSession.addManual(bytes(1));

      await settle();

      expect(queued.state, JobState.queued);

      localSession.dismiss(queued);

      await queued.finished;

      expect(queued.state, JobState.failed);
      expect(localSession.jobs, [running]);
      expect(localSession.queuedCount, 0);
      expect(localSession.retry(queued), isFalse);

      api.answer(matchOf('42'));

      await running.finished;

      expect(api.calls, 1);
      expect(localSession.activeCount, 0);
    });
  });
}

class _FailingDetails implements ReleaseDetailsService {
  @override
  Future<Album> details(ApiCandidate release) async {
    throw Exception('Metadata service unavailable');
  }

  @override
  Future<Album> complete(Album album) async => album;
}
