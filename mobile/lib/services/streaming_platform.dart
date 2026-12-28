import 'dart:async';

import 'package:flutter/services.dart';

/// Open only the supported HTTPS providers in the system browser or installed app.
class StreamingPlatform {
  static const _channel = MethodChannel('jamscan/streaming');
  Completer<Uri?>? _pending;

  Future<bool> open(Uri url) async {
    if (url.scheme != 'https' ||
        url.userInfo.isNotEmpty ||
        url.port != 443 ||
        !const {
          'accounts.spotify.com',
          'open.spotify.com',
          'music.apple.com',
        }.contains(url.host)) {
      return false;
    }
    return await _channel.invokeMethod<bool>('open', url.toString()) ?? false;
  }

  /// Only listen while the user is actively linking. A cold start or a late
  /// redirect cannot create a connection. SpotifyAccount validates the state.
  Future<Uri?> authorize(Uri url) async {
    if (_pending != null) return null;
    final pending = _pending = Completer<Uri?>();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'spotifyCallback' && !pending.isCompleted) {
        pending.complete(Uri.tryParse(call.arguments as String));
      }
    });
    try {
      if (!await open(url)) return null;
      return await pending.future.timeout(
        const Duration(minutes: 3),
        onTimeout: () => null,
      );
    } finally {
      _channel.setMethodCallHandler(null);
      _pending = null;
    }
  }

  void cancel() {
    final pending = _pending;
    if (pending != null && !pending.isCompleted) pending.complete(null);
  }
}
