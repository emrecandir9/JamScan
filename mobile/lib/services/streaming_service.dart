import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:http/http.dart' as http;

import '../models/album.dart';
import '../state/auth_controller.dart';
import 'spotify_account.dart';
import 'streaming_platform.dart';

enum MusicProvider {
  spotify('Spotify'),
  apple('Apple Music');

  const MusicProvider(this.label);
  final String label;
}

/// Provider requests run only after an explicit tap, independently of previews.
class StreamingService {
  StreamingService(
    this._auth, {
    http.Client? client,
    StreamingPlatform? platform,
    String clientId = const String.fromEnvironment('SPOTIFY_CLIENT_ID'),
    Future<DateTime?> Function(int)? createdAt,
  }) : _client = client ?? http.Client(),
       _platform = platform ?? StreamingPlatform() {
    spotify = SpotifyAccount(
      _auth,
      _client,
      _platform,
      clientId: clientId,
      createdAt: createdAt,
    );
  }

  final AuthController _auth;
  final StreamingPlatform _platform;
  final http.Client _client;
  late final SpotifyAccount spotify;

  static String _normal(String text) =>
      text.toLowerCase().trim().replaceAll(RegExp(r'\s+'), ' ');

  static String _artist(Album album) =>
      album.artist.trim().replaceFirst(RegExp(r' \(\d+\)$'), '');

  static String get _country {
    final code = PlatformDispatcher.instance.locale.countryCode ?? '';
    return RegExp(r'^[A-Z]{2}$').hasMatch(code) ? code : 'FR';
  }

  Uri search(Album album, MusicProvider provider) {
    final query = '${_artist(album)} ${album.title.trim()}'.trim();
    return provider == MusicProvider.spotify
        ? Uri(
            scheme: 'https',
            host: 'open.spotify.com',
            pathSegments: ['search', query, 'albums'],
          )
        : Uri.https('music.apple.com', '/${_country.toLowerCase()}/search', {
            'term': query,
          });
  }

  Future<bool> open(Uri url) async {
    try {
      return await _platform.open(url);
    } catch (_) {
      return false;
    }
  }

  /// Return a direct album URL only for a matching title and artist. A null
  /// result lets the UI offer a search instead of opening the wrong edition.
  Future<Uri?> resolve(Album album, MusicProvider provider) async {
    final user = _auth.user;
    final artist = _artist(album);
    final title = album.title.trim();
    if (artist.isEmpty || title.isEmpty) return null;
    final apple = provider == MusicProvider.apple;
    final token = apple ? null : await spotify.accessToken();
    if (!apple && (token == null || user != _auth.user)) return null;
    final uri = apple
        ? Uri.https('itunes.apple.com', '/search', {
            'term': '$artist $title',
            'country': _country,
            'media': 'music',
            'entity': 'album',
            'limit': '10',
          })
        : Uri.https('api.spotify.com', '/v1/search', {
            'q': 'album:$title artist:$artist',
            'type': 'album',
            'limit': '10',
          });
    final response = await _client
        .get(
          uri,
          headers: {if (token != null) 'Authorization': 'Bearer $token'},
        )
        .timeout(const Duration(seconds: 6));
    if (response.statusCode != 200) throw const FormatException();
    final body = jsonDecode(utf8.decode(response.bodyBytes));
    final rows = apple ? body['results'] : body['albums']['items'];
    if (rows is! List) throw const FormatException();
    for (final row in rows.whereType<Map>()) {
      final name = row[apple ? 'collectionName' : 'name'];
      if (name is! String || _normal(name) != _normal(title)) continue;
      if (apple) {
        final credit = row['artistName'];
        final id = row['collectionId'];
        if (credit is String &&
            _normal(credit) == _normal(artist) &&
            id is int &&
            id > 0) {
          return Uri.https(
            'music.apple.com',
            '/${_country.toLowerCase()}/album/$id',
          );
        }
      } else {
        final credits = row['artists'];
        final id = row['id'];
        if (credits is! List ||
            id is! String ||
            !RegExp(r'^[a-zA-Z0-9]{22}$').hasMatch(id)) {
          continue;
        }
        final matches = credits.whereType<Map>().any(
          (a) => a['name'] is String && _normal(a['name']) == _normal(artist),
        );
        if (matches &&
            row['restrictions'] == null &&
            row['is_playable'] != false) {
          return Uri.https('open.spotify.com', '/album/$id');
        }
      }
    }
    return null;
  }

  void dispose() {
    spotify.dispose();
    _client.close();
  }
}
