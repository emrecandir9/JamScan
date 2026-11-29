import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../mock/mock_catalog.dart';
import '../vision/geometry.dart';
import 'recognition_api.dart';

/// How the server identified a cover in a frame (`POST /scans`, S3-03).
enum ScanMethod {
  /// Matching details lined up as one flat cover: reliable on its own.
  geometry,

  /// Low-detail cover confirmed by its overall look: the app waits for a
  /// second answer before trusting it.
  appearance,
}

/// One album found in a whole camera frame.
class ScanCover {
  const ScanCover({
    required this.release,
    required this.corners,
    required this.method,
  });

  final ApiCandidate release;

  /// The cover's top-left, top-right, bottom-right and bottom-left corners
  /// as printed on the sleeve, normalised to the uploaded (upright) frame.
  /// Unlike a [Quad], the order follows the artwork, so a sleeve held
  /// sideways still gives an upright crop.
  final List<Point2> corners;
  final ScanMethod method;
}

/// Sends whole camera frames to the backend, which finds every known cover
/// in them with its outline.
abstract interface class FrameScanApi {
  /// Throws [RecognitionUnavailableException] when the service cannot be
  /// reached or fails.
  Future<List<ScanCover>> scan(Uint8List jpeg);
}

/// [FrameScanApi] over HTTP, at the same base URL as [HttpRecognitionApi].
class HttpFrameScanApi implements FrameScanApi {
  HttpFrameScanApi(
    this.baseUrl, {
    http.Client? client,
    this.timeout = const Duration(seconds: 4),
  }) : _client = client ?? http.Client();

  final Uri baseUrl;
  final http.Client _client;

  /// For the whole request. A later answer is of little use: the frames
  /// needed to carry its outlines forward are gone by then (S3-03).
  final Duration timeout;

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    final request = http.MultipartRequest('POST', baseUrl.resolve('scans'))
      ..files.add(
        http.MultipartFile.fromBytes('image', jpeg, filename: 'frame.jpg'),
      );
    final http.Response response;
    try {
      response = await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
    } on TimeoutException {
      throw const RecognitionUnavailableException('timeout');
    } on http.ClientException catch (error) {
      throw RecognitionUnavailableException(error.message);
    }
    if (response.statusCode != 200) {
      throw RecognitionUnavailableException('HTTP ${response.statusCode}');
    }
    try {
      return parseScan(jsonDecode(response.body));
    } on FormatException catch (error) {
      throw RecognitionUnavailableException('bad response: ${error.message}');
    } on TypeError {
      throw const RecognitionUnavailableException('bad response');
    }
  }
}

/// Parses the JSON body of `POST /scans`.
List<ScanCover> parseScan(Object? json) {
  if (json is! Map<String, Object?>) {
    throw const FormatException('Expected a JSON object.');
  }
  final covers = json['covers'];
  if (covers is! List) throw const FormatException('Missing covers.');
  return [
    for (final c in covers.cast<Map<String, Object?>>())
      ScanCover(
        release: ApiCandidate(
          releaseId: _releaseId(c['release_id']),
          artist: c['artist'] as String? ?? '',
          title: c['title'] as String? ?? '',
          year: (c['year'] as num?)?.toInt(),
          score: (c['score'] as num?)?.toDouble() ?? 0,
        ),
        corners: _corners(c['quad']),
        method: switch (c['method']) {
          'geometry' => ScanMethod.geometry,
          'appearance' => ScanMethod.appearance,
          final other => throw FormatException('Unknown method: $other'),
        },
      ),
  ];
}

String _releaseId(Object? id) {
  if (id is! String && id is! int) {
    throw const FormatException('Missing release_id.');
  }
  return '$id';
}

List<Point2> _corners(Object? quad) {
  if (quad is! List || quad.length != 4) {
    throw const FormatException('A quad needs four corners.');
  }
  return [
    for (final p in quad)
      if (p case [final num x, final num y] when x.isFinite && y.isFinite)
        Point2(x.toDouble(), y.toDouble())
      else
        throw const FormatException('A corner needs two numbers.'),
  ];
}

/// Offline stand-in used when no backend URL is configured: now and then
/// "finds" the next album of [MockCatalog] in the middle of the frame, so
/// the live flow can be demonstrated without a server.
class MockFrameScanApi implements FrameScanApi {
  MockFrameScanApi({
    this.delay = const Duration(milliseconds: 400),
    this.every = 6,
  });

  final Duration delay;

  /// One frame in [every] gets an album.
  final int every;
  int _calls = 0;
  int _albums = 0;

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    await Future<void>.delayed(delay);
    if (_calls++ % every != every - 1) return const [];
    final album = MockCatalog.all[_albums++ % MockCatalog.all.length];
    return [
      ScanCover(
        release: ApiCandidate(
          releaseId: album.id,
          artist: album.artist,
          title: album.title,
          year: album.year,
          score: 1,
        ),
        corners: const [
          Point2(0.2, 0.3),
          Point2(0.8, 0.3),
          Point2(0.8, 0.64),
          Point2(0.2, 0.64),
        ],
        method: ScanMethod.geometry,
      ),
    ];
  }
}
