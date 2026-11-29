import 'package:flutter/services.dart';

/// Reads single frames out of a video file (video import).
abstract interface class VideoFrameSource {
  /// Length of the video at [path], or null when it cannot be opened.
  Future<Duration?> duration(String path);

  /// Upright JPEG of the exact frame at [at], at most [maxSide] pixels on
  /// its longer side. Null when that frame cannot be read.
  Future<Uint8List?> frameAt(String path, Duration at, {int maxSide = 960});
}

/// Keeps the screen on while a long job runs.
abstract interface class ScreenWake {
  Future<void> keepAwake(bool on);
}

/// [VideoFrameSource] and [ScreenWake] backed by the operating system's
/// own video tools (`AVAssetImageGenerator` on iOS,
/// `MediaMetadataRetriever` on Android), over the `jamscan/video` channel.
class PlatformVideoFrames implements VideoFrameSource, ScreenWake {
  const PlatformVideoFrames([
    this._channel = const MethodChannel('jamscan/video'),
  ]);

  final MethodChannel _channel;

  @override
  Future<Duration?> duration(String path) async {
    try {
      final ms = await _channel.invokeMethod<int>('duration', {'path': path});
      return ms == null ? null : Duration(milliseconds: ms);
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<Uint8List?> frameAt(
    String path,
    Duration at, {
    int maxSide = 960,
  }) async {
    try {
      return await _channel.invokeMethod<Uint8List>('frameAt', {
        'path': path,
        'ms': at.inMilliseconds,
        'maxSide': maxSide,
      });
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> keepAwake(bool on) =>
      _channel.invokeMethod<void>('keepAwake', {'on': on});
}
