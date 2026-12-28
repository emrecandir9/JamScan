import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/models/album.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/recognition_error.dart';
import 'package:jamscan/services/recognition_service.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/services/scan_photo_service.dart';
import 'package:jamscan/vision/frame_quality.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/still_cover.dart';

/// Answers each scan with [covers], or throws [error].
class FakeFrameScanApi implements FrameScanApi {
  FakeFrameScanApi([this.covers = const []]);

  List<ScanCover> covers;
  Exception? error;
  final received = <Uint8List>[];

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    received.add(jpeg);
    if (error case final e?) throw e;
    return covers;
  }
}

/// Records which releases had their details loaded.
class RecordingDetails implements ReleaseDetailsService {
  final requested = <String>[];

  @override
  Future<Album> details(ApiCandidate release) async {
    requested.add(release.releaseId);
    return albumFromCandidate(release);
  }

  @override
  Future<Album> complete(Album album) async => album;
}

ScanCover cover(
  String id, {
  required List<double> box,
  ScanMethod method = ScanMethod.geometry,
  double score = 120,
}) {
  final [left, top, right, bottom] = box;

  return ScanCover(
    release: ApiCandidate(
      releaseId: id,
      artist: 'Artist $id',
      title: 'Album $id',
      year: 2000,
      score: score,
    ),
    corners: [
      Point2(left, top),
      Point2(right, top),
      Point2(right, bottom),
      Point2(left, bottom),
    ],
    method: method,
  );
}

PreparedPhoto photo({double sharpness = 100}) => PreparedPhoto(
  jpeg: Uint8List.fromList([1, 2, 3]),
  quality: CoverQuality(
    sharpness: sharpness,
    brightness: 120,
    highlights: 200,
    glare: 0,
    size: 0.8,
    skew: 0,
    motion: 0,
  ),
);

void main() {
  late FakeFrameScanApi api;
  late RecordingDetails details;

  ScanPhotoService service({PreparedPhoto? prepared}) => ScanPhotoService(
    api: api,
    details: details,
    prepare: (_) async => prepared ?? photo(),
    readPhoto: (_) async => Uint8List(1),
  );

  setUp(() {
    api = FakeFrameScanApi();
    details = RecordingDetails();
  });

  group('ScanPhotoService', () {
    test('backend failure must not be reported as an unknown album', () async {
      api.error = const RecognitionUnavailableException(
        'connection refused',
        kind: RecognitionErrorKind.connection,
      );

      final result = await service().identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.failure);
      expect(result.error?.kind, RecognitionErrorKind.connection);
      expect(result.error?.retryable, isTrue);
      expect(result.candidates, isEmpty);
      expect(details.requested, isEmpty);
    });

    test('one cover is a match with full details', () async {
      api.covers = [
        cover('1', box: [0.6, 0.6, 0.9, 0.9]),
      ];

      final steps = <RecognitionStep>[];

      final result = await service().identify(
        imagePath: 'photo.jpg',
        onStep: steps.add,
      );

      expect(result.kind, RecognitionOutcomeKind.match);
      expect(result.candidates.single.album.id, '1');
      expect(result.candidates.single.confidence, 1);
      expect(api.received.single, [1, 2, 3]);
      expect(details.requested, ['1']);

      expect(steps, [
        RecognitionStep.checkingPhoto,
        RecognitionStep.matchingCover,
        RecognitionStep.loadingDetails,
      ]);
    });

    test('an appearance answer is a match at its similarity', () async {
      api.covers = [
        cover(
          '1',
          box: [0.2, 0.2, 0.8, 0.8],
          method: ScanMethod.appearance,
          score: 0.83,
        ),
      ];

      final result = await service().identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.match);
      expect(result.candidates.single.confidence, 0.83);
    });

    test('several covers: the one holding the centre wins', () async {
      api.covers = [
        cover('edge', box: [0, 0, 0.3, 0.3]),
        cover('centre', box: [0.3, 0.3, 0.7, 0.7]),
      ];

      final result = await service().identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.match);
      expect(result.candidates.single.album.id, 'centre');
      expect(details.requested, ['centre']);
    });

    test('several covers off the centre are listed, nearest first', () async {
      api.covers = [
        cover('far', box: [0, 0, 0.2, 0.2]),
        cover('near', box: [0.55, 0.1, 0.95, 0.45]),
        cover('far', box: [0.7, 0.7, 1, 1]),
      ];

      final result = await service().identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.candidates);
      expect(result.candidates.map((c) => c.album.id), ['near', 'far']);

      // Details load only for the cover the user picks.
      expect(details.requested, isEmpty);
    });

    test('no cover: not recognised, or too blurry for a soft photo', () async {
      final sharp = await service().identify(imagePath: 'photo.jpg');

      final soft = await service(prepared: photo(sharpness: 10))
          .identify(imagePath: 'photo.jpg');

      final usedAnyway = await service(prepared: photo(sharpness: 10))
          .identify(imagePath: 'photo.jpg', skipQualityCheck: true);

      expect(sharp.kind, RecognitionOutcomeKind.notRecognised);
      expect(soft.kind, RecognitionOutcomeKind.tooBlurry);
      expect(usedAnyway.kind, RecognitionOutcomeKind.notRecognised);

      expect(sharp.error, isNull);
      expect(soft.error, isNull);
      expect(usedAnyway.error, isNull);
    });

    test('a soft photo with a cover found is still a match', () async {
      api.covers = [
        cover('1', box: [0.2, 0.2, 0.8, 0.8]),
      ];

      final result = await service(prepared: photo(sharpness: 10))
          .identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.match);
    });

    test('service timeout is a retryable failure', () async {
      api.error = const RecognitionUnavailableException(
        'timeout',
        kind: RecognitionErrorKind.timeout,
      );

      final result = await service().identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.failure);
      expect(result.error?.kind, RecognitionErrorKind.timeout);
      expect(result.error?.retryable, isTrue);
      expect(result.candidates, isEmpty);
      expect(details.requested, isEmpty);
    });

    test('unreadable photo is a non-retryable image failure', () async {
      final result = await ScanPhotoService(
        api: api,
        readPhoto: (_) async => throw const FormatException('Invalid image'),
      ).identify(imagePath: 'photo.jpg');

      expect(result.kind, RecognitionOutcomeKind.failure);
      expect(result.error?.kind, RecognitionErrorKind.invalidImage);
      expect(result.error?.retryable, isFalse);
      expect(result.candidates, isEmpty);
      expect(api.received, isEmpty);
      expect(details.requested, isEmpty);
    });

    test('missing photo is a non-retryable image failure', () async {
      final result = await service().identify();

      expect(result.kind, RecognitionOutcomeKind.failure);
      expect(result.error?.kind, RecognitionErrorKind.invalidImage);
      expect(result.error?.retryable, isFalse);
      expect(api.received, isEmpty);
      expect(details.requested, isEmpty);
    });

    test('recognition recovers after the backend becomes available', () async {
      final recognition = service();

      api.error = const RecognitionUnavailableException(
        'connection refused',
        kind: RecognitionErrorKind.connection,
      );

      final failed = await recognition.identify(imagePath: 'photo.jpg');

      expect(failed.kind, RecognitionOutcomeKind.failure);
      expect(failed.error?.kind, RecognitionErrorKind.connection);
      expect(api.received, hasLength(1));
      expect(details.requested, isEmpty);

      // Simulate restarting the backend.
      api.error = null;
      api.covers = [
        cover('1', box: [0.2, 0.2, 0.8, 0.8]),
      ];

      final recovered = await recognition.identify(imagePath: 'photo.jpg');

      expect(recovered.kind, RecognitionOutcomeKind.match);
      expect(recovered.candidates.single.album.id, '1');
      expect(recovered.error, isNull);

      // Exactly one initial request and one retry, using equal image bytes.
      expect(api.received, hasLength(2));
      expect(api.received.first, orderedEquals(api.received.last));

      // Album details are retrieved only after successful recognition.
      expect(details.requested, ['1']);
    });

    test('sends a real photo, prepared off the main isolate', () async {
      final dir = Directory.systemTemp.createTempSync('jamscan_test');

      addTearDown(() => dir.deleteSync(recursive: true));

      final path = '${dir.path}/photo.jpg';

      File(
        path,
      ).writeAsBytesSync(img.encodeJpg(img.Image(width: 2000, height: 1500)));

      await ScanPhotoService(api: api).identify(imagePath: path);

      final sent = img.decodeJpg(api.received.single)!;

      expect([sent.width, sent.height], [960, 720]);
    });
  });
}
