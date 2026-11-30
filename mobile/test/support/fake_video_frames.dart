import 'dart:async';
import 'dart:typed_data';

import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/recognition_api.dart';
import 'package:jamscan/services/video_frames.dart';
import 'package:jamscan/vision/geometry.dart';
import 'package:jamscan/vision/video_sampler.dart';

/// A video of [length] whose frames are one byte each: the frame time in
/// tenths of a second. `null` length means the video cannot be opened.
class FakeVideoFrames implements VideoFrameSource, ScreenWake {
  FakeVideoFrames({this.length = const Duration(seconds: 2)});

  Duration? length;
  final List<bool> wakeCalls = [];

  @override
  Future<Duration?> duration(String path) async => length;

  @override
  Future<Uint8List?> frameAt(
    String path,
    Duration at, {
    int maxSide = 960,
  }) async => Uint8List.fromList([at.inMilliseconds ~/ 100 % 256]);

  @override
  Future<void> keepAwake(bool on) async => wakeCalls.add(on);
}

/// Sampler over [FakeVideoFrames] that treats every frame as sharp, so the
/// first candidate of each window (window start + 125 ms) is kept.
VideoSampler fakeSampler(VideoFrameSource frames) =>
    VideoSampler(frames, measure: (_) async => 1000);

/// Like [fakeSampler], but windows starting in [from, to) ms are blurry.
VideoSampler blurrySampler(
  VideoFrameSource frames, {
  required int from,
  required int to,
}) => VideoSampler(
  frames,
  measure: (jpeg) async {
    final window = windowOf(jpeg);
    return window >= from && window < to ? 0 : 1000;
  },
);

/// Start (ms) of the 500 ms window a [FakeVideoFrames] frame came from.
int windowOf(Uint8List jpeg) => jpeg.first * 100 ~/ 500 * 500;

ApiCandidate release(String id, {String? title, String artist = 'Artist'}) =>
    ApiCandidate(
      releaseId: id,
      artist: artist,
      title: title ?? id,
      score: 0.9,
      year: 1977,
    );

ScanCover geometryCover(String id, {double side = 0.3, String? title}) =>
    ScanCover(
      release: release(id, title: title),
      corners: [
        const Point2(0.1, 0.1),
        Point2(0.1 + side, 0.1),
        Point2(0.1 + side, 0.1 + side),
        Point2(0.1, 0.1 + side),
      ],
      method: ScanMethod.geometry,
    );

/// `/scans` answering by window start; [failures] counts how many times a
/// window's frame throws before it answers.
class ScriptedScanApi implements FrameScanApi {
  ScriptedScanApi({
    this.byWindow = const {},
    Map<int, int>? failures,
    this.alwaysFail = false,
    this.delay = Duration.zero,
  }) : failures = failures ?? {};

  final Map<int, List<ScanCover>> byWindow;
  final Map<int, int> failures;
  final bool alwaysFail;
  final Duration delay;
  int calls = 0;
  int inFlight = 0;
  int maxInFlight = 0;

  @override
  Future<List<ScanCover>> scan(Uint8List jpeg) async {
    calls++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      await Future<void>.delayed(delay);
      final window = windowOf(jpeg);
      final left = failures[window] ?? 0;
      if (alwaysFail || left > 0) {
        failures[window] = left - 1;
        throw const RecognitionUnavailableException('scripted');
      }
      return byWindow[window] ?? const [];
    } finally {
      inFlight--;
    }
  }
}
