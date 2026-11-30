import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../models/album.dart';
import '../vision/geometry.dart';
import '../vision/still_cover.dart';
import 'frame_scan_api.dart';
import 'recognition_api.dart';
import 'recognition_service.dart';
import 'release_details_service.dart';

/// [RecognitionService] for photos the user takes or imports (S3-03): the
/// whole photo goes to `POST /scans` like a live camera frame, and the
/// server finds the covers in it.
class ScanPhotoService implements RecognitionService {
  ScanPhotoService({
    required this.api,
    this.details = const BasicReleaseDetails(),
    Future<PreparedPhoto> Function(Uint8List bytes)? prepare,
    Future<Uint8List> Function(String path)? readPhoto,
  }) : _prepare = prepare ?? _prepareInBackground,
       _readPhoto = readPhoto ?? _readFile;

  final FrameScanApi api;
  final ReleaseDetailsService details;
  final Future<PreparedPhoto> Function(Uint8List bytes) _prepare;

  /// Reads the photo file. Replaceable so end-to-end widget tests can run
  /// without real file I/O, which does not complete inside `testWidgets`.
  final Future<Uint8List> Function(String path) _readPhoto;

  static Future<Uint8List> _readFile(String path) => File(path).readAsBytes();

  static Future<PreparedPhoto> _prepareInBackground(Uint8List bytes) =>
      Isolate.run(() => preparePhoto(bytes));

  @override
  Future<RecognitionOutcome> identify({
    String? imagePath,
    bool skipQualityCheck = false,
    void Function(RecognitionStep step)? onStep,
  }) async {
    const notRecognised = RecognitionOutcome(
      RecognitionOutcomeKind.notRecognised,
    );
    onStep?.call(RecognitionStep.checkingPhoto);
    if (imagePath == null) return notRecognised;
    final PreparedPhoto photo;
    try {
      photo = await _prepare(await _readPhoto(imagePath));
    } on Exception {
      return notRecognised;
    }

    onStep?.call(RecognitionStep.matchingCover);
    final List<ScanCover> found;
    try {
      found = pickCovers(await api.scan(photo.jpeg));
    } on Exception {
      // Network errors, timeouts and server errors: shown like an unknown
      // album, with the same fallbacks (defect D1, docs/S2-08.md).
      return notRecognised;
    }

    if (found.isEmpty) {
      // "Use anyway" sends the same photo again, so it skips this verdict.
      return !skipQualityCheck && photo.isPoor
          ? const RecognitionOutcome(RecognitionOutcomeKind.tooBlurry)
          : notRecognised;
    }
    if (found.length == 1) {
      onStep?.call(RecognitionStep.loadingDetails);
      final cover = found.single;
      return RecognitionOutcome(
        RecognitionOutcomeKind.match,
        candidates: [
          RecognitionCandidate(
            await _albumFor(cover.release),
            _confidence(cover),
          ),
        ],
      );
    }
    // Listed with what recognition returned; the scan flow loads the full
    // details of the one the user picks, so unpicked covers cost no
    // metadata requests.
    return RecognitionOutcome(
      RecognitionOutcomeKind.candidates,
      candidates: [
        for (final c in found)
          RecognitionCandidate(albumFromCandidate(c.release), _confidence(c)),
      ],
    );
  }

  Future<Album> _albumFor(ApiCandidate release) async {
    try {
      return await details.details(release);
    } on Exception {
      // Details are a bonus: the album is identified even if they fail.
      return albumFromCandidate(release);
    }
  }
}

/// The covers to offer for a photo, each album once: the one that holds the
/// centre of the photo when exactly one does (the user framed it there),
/// otherwise every album found, nearest the centre first.
List<ScanCover> pickCovers(List<ScanCover> covers) {
  const centre = Point2(0.5, 0.5);
  final seen = <String>{};
  final unique = [
    for (final c in covers)
      if (seen.add(c.release.releaseId)) c,
  ];
  final central = [
    for (final c in unique)
      if (pointInPolygon(centre, c.corners)) c,
  ];
  if (central.length == 1) return central;

  double offCentre(ScanCover c) {
    var sum = const Point2(0, 0);
    for (final p in c.corners) {
      sum = sum + p;
    }
    return (sum * 0.25).distanceTo(centre);
  }

  return unique..sort((a, b) => offCentre(a).compareTo(offCentre(b)));
}

/// Shown as "% match". A geometry answer is a verified cover (its score
/// counts matching details, not a probability); an appearance answer
/// carries the cosine similarity of the artwork.
double _confidence(ScanCover cover) => switch (cover.method) {
  ScanMethod.geometry => 1,
  ScanMethod.appearance => cover.release.score.clamp(0, 1).toDouble(),
};
