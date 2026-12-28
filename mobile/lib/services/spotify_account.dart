import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../state/auth_controller.dart';
import 'streaming_platform.dart';

/// Public-client OAuth. Only the refresh token survives an app restart.
class SpotifyAccount extends ChangeNotifier {
  SpotifyAccount(
    this._auth,
    this._client,
    this._platform, {
    this.clientId = const String.fromEnvironment('SPOTIFY_CLIENT_ID'),
    this.createdAt,
  }) {
    _auth.addListener(_profileChanged);
    _profileChanged();
  }

  static const redirect = 'com.jamscan.spotify://callback';
  static const _storage = FlutterSecureStorage();
  final AuthController _auth;
  final http.Client _client;
  final StreamingPlatform _platform;
  final String clientId;
  final Future<DateTime?> Function(int)? createdAt;
  int? _profile;
  String? _key;
  String? _token;
  DateTime? _expires;
  int _generation = 0;
  bool _linked = false;
  bool _busy = false;
  bool _authorizing = false;
  String? _error;
  Future<void> _ready = Future.value();

  bool get configured => clientId.trim().isNotEmpty;
  bool get linked => _linked;
  bool get busy => _busy;
  bool get authorizing => _authorizing;
  String? get error => _error;
  Future<void> get ready => _ready;

  void _profileChanged() {
    final id = _auth.user?.id;
    if (_profile == id) return;
    _profile = id;
    _generation++;
    _platform.cancel();
    _key = _token = _error = null;
    _linked = false;
    _authorizing = false;
    _busy = configured && id != null;
    _ready = _busy ? _restore(id!, _generation) : Future.value();
    notifyListeners();
  }

  Future<void> _restore(int id, int generation) async {
    try {
      // A new installation can reuse numeric SQLite IDs while iOS Keychain
      // still has a previous installation's data.
      final created = await createdAt?.call(id);
      if (createdAt != null && created == null) throw const FormatException();
      final key =
          'jamscan.spotify.v1.$clientId.$id.${created?.millisecondsSinceEpoch ?? 0}';
      final saved = await _storage.read(key: key);
      if (generation != _generation) return;
      _key = key;
      _linked = saved != null && saved.isNotEmpty;
    } catch (_) {
      if (generation == _generation) {
        _error = 'Could not read the Spotify connection. Try again.';
      }
    } finally {
      _finish(generation);
    }
  }

  static String _random() {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(32, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  Future<void> link() async {
    final id = _profile;
    if (!configured || id == null || _busy || linked) return;
    final generation = ++_generation;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      if (_key == null) {
        _ready = _restore(id, generation);
        await _ready;
        return;
      }
      final verifier = _random();
      final state = _random();
      final digest = await Sha256().hash(ascii.encode(verifier));
      if (generation != _generation) return;
      _authorizing = true;
      notifyListeners();
      final callback = await _platform.authorize(
        Uri.https('accounts.spotify.com', '/authorize', {
          'response_type': 'code',
          'client_id': clientId,
          'redirect_uri': redirect,
          'state': state,
          'code_challenge_method': 'S256',
          'code_challenge': base64Url.encode(digest.bytes).replaceAll('=', ''),
          'show_dialog': 'true',
        }),
      );
      if (generation != _generation) return;
      _authorizing = false;
      notifyListeners();
      if (callback == null ||
          callback.scheme != 'com.jamscan.spotify' ||
          callback.authority != 'callback' ||
          callback.path.isNotEmpty ||
          callback.hasFragment ||
          callback.queryParameters['state'] != state ||
          callback.queryParameters.containsKey('error') ||
          (callback.queryParameters['code'] ?? '').isEmpty) {
        _error = 'Spotify was not linked. You can try again.';
        return;
      }
      await _exchange({
        'grant_type': 'authorization_code',
        'code': callback.queryParameters['code']!,
        'redirect_uri': redirect,
        'code_verifier': verifier,
      }, generation);
    } catch (_) {
      if (generation == _generation) {
        _error = 'Could not link Spotify. Try again.';
      }
    } finally {
      _finish(generation);
    }
  }

  void cancel() {
    _generation++;
    _platform.cancel();
    _authorizing = false;
    _busy = false;
    notifyListeners();
  }

  Future<bool> unlink() async {
    final key = _key;
    if (key == null) return false;
    final generation = ++_generation;
    _platform.cancel();
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      await _storage.delete(key: key);
      if (generation != _generation) return false;
      _token = null;
      _linked = false;
      return true;
    } catch (_) {
      if (generation == _generation) {
        _error = 'Could not unlink Spotify. Try again.';
      }
      return false;
    } finally {
      _finish(generation);
    }
  }

  void _finish(int generation) {
    if (generation != _generation) return;
    _authorizing = false;
    _busy = false;
    notifyListeners();
  }

  Future<String?> accessToken() async {
    final generation = _generation;
    await ready;
    if (generation != _generation || !_linked || _busy) return null;
    if (_token != null && DateTime.now().isBefore(_expires!)) return _token;
    final refresh = await _storage.read(key: _key!);
    if (generation != _generation || refresh == null) return null;
    await _exchange({
      'grant_type': 'refresh_token',
      'refresh_token': refresh,
    }, generation);
    return generation == _generation ? _token : null;
  }

  Future<void> _exchange(Map<String, String> params, int generation) async {
    final response = await _client
        .post(
          Uri.https('accounts.spotify.com', '/api/token'),
          body: {...params, 'client_id': clientId},
        )
        .timeout(const Duration(seconds: 8));
    if (generation != _generation) return;
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode != 200) {
      if (linked && body['error'] == 'invalid_grant') await unlink();
      throw const FormatException();
    }
    final token = body['access_token'] as String;
    final refresh = body['refresh_token'] as String?;
    final seconds = body['expires_in'] as int;
    if (token.isEmpty ||
        seconds <= 0 ||
        (!linked && refresh == null) ||
        refresh == '') {
      throw const FormatException();
    }
    if (refresh != null) {
      await _storage.write(key: _key!, value: refresh);
      if (generation != _generation) return;
    }
    _linked = true;
    _token = token;
    _expires = DateTime.now().add(Duration(seconds: seconds - 30));
  }

  @override
  void dispose() {
    _generation++;
    _auth.removeListener(_profileChanged);
    _platform.cancel();
    super.dispose();
  }
}
