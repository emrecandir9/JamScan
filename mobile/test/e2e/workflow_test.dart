import 'dart:typed_data';

import 'package:jamscan/services/recognition_error.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:jamscan/services/gallery_import_service.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/scan_photo_service.dart';
import 'package:jamscan/state/preview_player.dart';
import 'package:jamscan/vision/frame_quality.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/still_cover.dart';

import '../support/fake_preview_audio.dart';
import '../support/fake_release_api.dart';
import '../support/test_app.dart';

/// S2-08: the complete recognition workflow through the whole app.
///
/// Only the edges are fake: the camera and gallery, the recognition
/// endpoint (`POST /scans`), the release endpoints (`GET /releases/...`)
/// and the audio engine. Everything in between is the real code: the photo
/// flow, `ScanPhotoService`, the S2-05 metadata cache, the S2-07 release
/// services, Album Details and the S2-06 preview player.

const _previewUrl = 'https://audio.itunes.example/so-what.m4a';
const _partialBanner = 'Showing saved info – some details may be missing';

/// Frame recognition backend that gives scripted answers in order. An
/// answer is a list of [ScanCover]s or an exception to throw (backend
/// unavailable).
class ScriptedFrameScanApi implements FrameScanApi {
  ScriptedFrameScanApi(this.answers);

  final List<Object> answers;
  int calls = 0;

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    final answer = answers[calls.clamp(0, answers.length - 1)];
    calls++;
    if (answer is List<ScanCover>) return answer;
    throw answer;
  }
}

/// [release] found in the photo inside the normalised box [l, t, r, b].
ScanCover _found(ApiCandidate release, List<double> box) {
  final [l, t, r, b] = box;
  return ScanCover(
    release: release,
    corners: [Point2(l, t), Point2(r, t), Point2(r, b), Point2(l, b)],
    method: ScanMethod.geometry,
  );
}

/// [release] filling the middle of the photo.
List<ScanCover> _centred(ApiCandidate release) => [
  _found(release, [0.2, 0.2, 0.8, 0.8]),
];

const _kindOfBlue = ApiCandidate(
  releaseId: kindOfBlueId,
  artist: 'Miles Davis',
  title: 'Kind Of Blue',
  year: 1959,
  score: 0.91,
);

const _blueTrain = ApiCandidate(
  releaseId: '2914120',
  artist: 'John Coltrane',
  title: 'Blue Train',
  year: 1957,
  score: 0.64,
);

/// A sharp photo, as the real preparation step would return.
PreparedPhoto _preparedPhoto(Uint8List _) => PreparedPhoto(
  jpeg: Uint8List.fromList([1, 2, 3]),
  quality: const CoverQuality(
    sharpness: 100,
    brightness: 120,
    highlights: 200,
    glare: 0,
    size: 0.3,
    skew: 0,
    motion: 0,
  ),
);

/// The app wired to real services, with fakes only at the edges.
class Workflow {
  Workflow({required List<Object> recognitions, FakeReleaseApi? releases})
    : recognition = ScriptedFrameScanApi(recognitions),
      releases = releases ?? FakeReleaseApi();

  final ScriptedFrameScanApi recognition;
  final FakeReleaseApi releases;
  final camera = FakeCamera()..result = capturedPhoto();
  final gallery = FakeGallery();
  final engines = <FakePreviewAudio>[];
  late final PreviewPlayer player;

  Future<void> start(WidgetTester tester) async {
    final services = realServices(releases);
    player = PreviewPlayer(
      audioFactory: () {
        final audio = FakePreviewAudio();
        engines.add(audio);
        return audio;
      },
    );
    await pumpApp(
      tester,
      dependencies: testDependencies(
        camera: camera,
        gallery: gallery,
        recognition: ScanPhotoService(
          api: recognition,
          details: services.details,
          prepare: (bytes) async => _preparedPhoto(bytes),
          readPhoto: (path) async => Uint8List.fromList([0]),
        ),
        catalog: services.catalog,
        releaseDetails: services.details,
        player: player,
      ),
    );
  }
}

void main() {
  testWidgets('E2E-1 camera photo: match, Album Details and preview playback', (
    tester,
  ) async {
    final app = Workflow(recognitions: [_centred(_kindOfBlue)]);
    await app.start(tester);

    await tapKey(tester, 'capture.shutter');

    expect(app.recognition.calls, 1);
    expect(app.releases.releaseRequests, [kindOfBlueId]);
    expect(inResultCard('Kind Of Blue'), findsOneWidget);

    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();

    // Real Discogs metadata from GET /releases/{id}, through the cache.
    expect(find.text('Columbia'), findsOneWidget);
    expect(find.text('CL 1355'), findsOneWidget);
    expect(find.text('So What'), findsOneWidget);
    expect(find.text('Freddie Freeloader'), findsOneWidget);
    expect(find.text(_partialBanner), findsNothing);

    // So What has a preview, Freddie Freeloader has none.
    expect(find.byTooltip('Preview unavailable'), findsOneWidget);
    await tester.tap(find.byTooltip('Play preview').first);
    await tester.pumpAndSettle();

    expect(app.player.isPlaying, isTrue);
    expect(app.engines.single.url, _previewUrl);
    expect(app.engines.single.limit, const Duration(seconds: 30));
    expect(find.byKey(const Key('miniPlayer')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('E2E-2 gallery import: match and Album Details', (tester) async {
    final app = Workflow(recognitions: [_centred(_kindOfBlue)]);
    app.gallery.result = GalleryImportResult(
      GalleryImportStatus.selected,
      image: XFile(testPhotoPath),
    );
    await app.start(tester);

    await tapKey(tester, 'capture.gallery');
    await tapKey(tester, 'gallery.photo');

    expect(app.recognition.calls, 1);
    expect(inResultCard('Kind Of Blue'), findsOneWidget);
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    expect(find.text('Columbia'), findsOneWidget);
  });

  testWidgets('E2E-3 ranked candidates: details load only for the pick', (
    tester,
  ) async {
    final app = Workflow(
      recognitions: [
        // Two sleeves side by side, neither in the middle of the photo.
        [
          _found(_kindOfBlue, [0.05, 0.2, 0.45, 0.8]),
          _found(_blueTrain, [0.55, 0.2, 0.95, 0.8]),
        ],
      ],
    );
    await app.start(tester);

    await tapKey(tester, 'capture.shutter');

    expect(find.text('Which one is it?'), findsOneWidget);
    expect(find.text('Kind Of Blue'), findsOneWidget);
    expect(find.text('Blue Train'), findsOneWidget);
    expect(app.releases.releaseRequests, isEmpty);

    await tester.tap(find.text('Kind Of Blue'));
    await tester.pumpAndSettle();

    expect(app.releases.releaseRequests, [kindOfBlueId]);
    expect(inResultCard('Kind Of Blue'), findsOneWidget);
    expect(inResultCard('So What'), findsOneWidget);
  });

  testWidgets('E2E-4 no match: manual search finds the album', (tester) async {
    final app = Workflow(recognitions: [<ScanCover>[]]);
    await app.start(tester);

    await tapKey(tester, 'capture.shutter');

    expect(find.text("We couldn't identify this album"), findsOneWidget);
    await tester.tap(find.text('Search manually'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('search.field')), 'kind');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Kind Of Blue'));
    await tester.pumpAndSettle();

    expect(app.releases.searchRequests, ['kind']);
    expect(inResultCard('Kind Of Blue'), findsOneWidget);
  });

  testWidgets(
    'E2E-5 recognition backend unavailable: retry and recovery work',
    (tester) async {
      final app = Workflow(
        recognitions: [
          const RecognitionUnavailableException(
            'connection refused',
            kind: RecognitionErrorKind.connection,
          ),
          _centred(_kindOfBlue),
        ],
      );

      await app.start(tester);

      // Initial recognition request fails.
      await tapKey(tester, 'capture.shutter');

      // A connection failure must not be reported as an unknown album.
      expect(find.text("We couldn't identify this album"), findsNothing);

      expect(find.text('Connection unavailable'), findsOneWidget);

      // Recovery actions are available.
      expect(find.text('Retry recognition'), findsOneWidget);
      expect(find.text('Search manually'), findsOneWidget);
      expect(find.text('Retake photo'), findsOneWidget);
      expect(find.text('Back to camera'), findsOneWidget);

      expect(app.recognition.calls, 1);

      // Simulate the backend becoming available again.
      await tester.tap(find.text('Retry recognition'));
      await tester.pumpAndSettle();

      // Recognition succeeds without taking another photo.
      expect(inResultCard('Kind Of Blue'), findsOneWidget);

      // Exactly one initial request and one retry.
      expect(app.recognition.calls, 2);

      // The error panel disappears after successful recovery.
      expect(find.text('Connection unavailable'), findsNothing);
      expect(find.text('Retry recognition'), findsNothing);

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('S3-08 repeated recognition failures allow another retry', (
    tester,
  ) async {
    final app = Workflow(
      recognitions: [
        const RecognitionUnavailableException(
          'connection refused',
          kind: RecognitionErrorKind.connection,
        ),
        const RecognitionUnavailableException(
          'timeout',
          kind: RecognitionErrorKind.timeout,
        ),
        _centred(_kindOfBlue),
      ],
    );

    await app.start(tester);

    await tapKey(tester, 'capture.shutter');

    expect(find.text('Connection unavailable'), findsOneWidget);
    expect(app.recognition.calls, 1);

    // First retry also fails.
    await tester.tap(find.text('Retry recognition'));
    await tester.pumpAndSettle();

    expect(find.text('Recognition timed out'), findsOneWidget);
    expect(find.text('Retry recognition'), findsOneWidget);
    expect(app.recognition.calls, 2);

    // Second retry succeeds.
    await tester.tap(find.text('Retry recognition'));
    await tester.pumpAndSettle();

    expect(inResultCard('Kind Of Blue'), findsOneWidget);
    expect(app.recognition.calls, 3);

    expect(find.text('Recognition timed out'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('E2E-6 metadata backend unavailable: album opens as partial', (
    tester,
  ) async {
    final app = Workflow(
      recognitions: [_centred(_kindOfBlue)],
      releases: FakeReleaseApi()..failing = true,
    );
    await app.start(tester);

    await tapKey(tester, 'capture.shutter');

    // Identified from recognition data even though Discogs is down.
    expect(inResultCard('Kind Of Blue'), findsOneWidget);
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    expect(find.text(_partialBanner), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('E2E-7 album without previews: playback is disabled', (
    tester,
  ) async {
    final json = kindOfBlueJson();
    json['tracks'] = [
      for (final track in json['tracks']! as List)
        {...(track as Map<String, Object?>), 'preview_url': null},
    ];
    json['preview_status'] = 'none_found';
    final app = Workflow(
      recognitions: [_centred(_kindOfBlue)],
      releases: FakeReleaseApi(releases: {kindOfBlueId: json}),
    );
    await app.start(tester);

    await tapKey(tester, 'capture.shutter');
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();

    expect(find.text('No previews available for this album.'), findsOneWidget);
    expect(find.byTooltip('Play preview'), findsNothing);
    expect(find.byTooltip('Preview unavailable'), findsNWidgets(2));
    expect(app.engines, isEmpty);
  });
}
