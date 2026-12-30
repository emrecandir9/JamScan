import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

/// The server's key for catalogue additions (S4-06), from
/// `--dart-define=JAMSCAN_ADDITIONS_KEY=...`. Empty means the app never
/// offers covers: the server refuses additions without it.
const additionsKey = String.fromEnvironment('JAMSCAN_ADDITIONS_KEY');

/// What the server did with a cover offered after a failed scan (S3-06).
enum AdditionStatus {
  /// The photo shows the picked album's cover: it is recognised after the
  /// next catalogue update.
  queued,
  alreadyKnown,
  alreadyQueued,

  /// Discogs has no usable cover for the album.
  noCover,

  /// The album's cover was not found in the photo (a wrong pick, or a
  /// photo of something else), so nothing was added.
  notVerified,

  /// Not sent or no answer: offline, no backend, or a server error.
  failed,
}

/// Offers the cover of a manually picked album for recognition, with the
/// photo that was not recognised (`POST /catalogue/additions`).
abstract interface class CatalogueApi {
  /// Never throws: problems come back as [AdditionStatus.failed].
  Future<AdditionStatus> suggest(String releaseId, String photoPath);
}

/// Used without a backend: nothing is sent.
class NoCatalogueApi implements CatalogueApi {
  const NoCatalogueApi();

  @override
  Future<AdditionStatus> suggest(String releaseId, String photoPath) async =>
      AdditionStatus.failed;
}

class HttpCatalogueApi implements CatalogueApi {
  HttpCatalogueApi(
    this.baseUrl, {
    required this.key,
    String? deviceId,
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
  }) : deviceId = deviceId ?? randomDeviceId(),
       _client = client ?? http.Client();

  final Uri baseUrl;

  /// Sent as `X-JamScan-Key`; the server refuses additions without it.
  final String key;

  /// Sent as `X-JamScan-Device`, so the server's rate limit counts this
  /// phone on its own. A random id for each app start: it identifies no
  /// one, and limits only need it to hold for an hour.
  final String deviceId;
  final http.Client _client;

  /// The server downloads the cover from Discogs before it answers.
  final Duration timeout;

  @override
  Future<AdditionStatus> suggest(String releaseId, String photoPath) async {
    // Only Discogs releases can be added (not sample or local albums).
    if (int.tryParse(releaseId) case final id? when id > 0) {
      try {
        final photo = await File(photoPath).readAsBytes();
        final request =
            http.MultipartRequest(
                'POST',
                baseUrl.resolve('catalogue/additions'),
              )
              ..headers['X-JamScan-Key'] = key
              ..headers['X-JamScan-Device'] = deviceId
              ..fields['release_id'] = '$id'
              ..files.add(
                http.MultipartFile.fromBytes(
                  'image',
                  photo,
                  filename: 'photo.jpg',
                ),
              );
        final response = await _client
            .send(request)
            .then(http.Response.fromStream)
            .timeout(timeout);
        if (response.statusCode != 200) return AdditionStatus.failed;
        return parseAdditionStatus(jsonDecode(response.body));
      } on Exception {
        return AdditionStatus.failed;
      }
    }
    return AdditionStatus.failed;
  }
}

/// 16 random hex digits.
String randomDeviceId([Random? random]) {
  final source = random ?? Random.secure();
  return [
    for (var i = 0; i < 8; i++)
      source.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

AdditionStatus parseAdditionStatus(Object? json) {
  final status = json is Map<String, Object?> ? json['status'] : null;
  return switch (status) {
    'queued' => AdditionStatus.queued,
    'already_known' => AdditionStatus.alreadyKnown,
    'already_queued' => AdditionStatus.alreadyQueued,
    'no_cover' => AdditionStatus.noCover,
    'not_verified' => AdditionStatus.notVerified,
    _ => AdditionStatus.failed,
  };
}
