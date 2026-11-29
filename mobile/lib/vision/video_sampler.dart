import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../services/video_frames.dart';
import 'gray_image.dart';
import 'optical_flow.dart';

/// A frame read from the video, with how sharp it is.
class SampledFrame {
  const SampledFrame(this.at, this.jpeg, this.sharpness);

  final Duration at;

  /// Upright JPEG, ready for `POST /scans`.
  final Uint8List jpeg;
  final double sharpness;
}

/// One slice of the video and the frame kept for it.
class SampleWindow {
  const SampleWindow(this.start, [this.frame]);

  final Duration start;

  /// The sharpest readable frame, or null when every candidate was
  /// unreadable or too blurry.
  final SampledFrame? frame;

  bool get blurry => frame == null;
}

/// A stretch of the video with no usable frame.
class BlurryStretch {
  const BlurryStretch(this.start, this.end);

  final Duration start;
  final Duration end;
}

typedef SharpnessMeasure = Future<double> Function(Uint8List jpeg);

/// Picks the frames of a video worth sending for recognition: the sharpest
/// of a few candidates in every [window] (video import).
class VideoSampler {
  VideoSampler(
    this.source, {
    this.window = const Duration(milliseconds: 500),
    this.candidates = 2,
    this.minSharpness = 150,
    SharpnessMeasure? measure,
  }) : measure = measure ?? _measureInIsolate;

  final VideoFrameSource source;
  final Duration window;

  /// Frames looked at per window, spread evenly across it.
  final int candidates;

  /// Below this (variance of the Laplacian over the whole frame at 320 px)
  /// a window counts as blurry. On the shop clips smeared walking frames
  /// scored 84 to 136 and readable ones 350 and up (sharp shelves 800 to
  /// 3000), so 150 only drops frames nothing can be read from.
  final double minSharpness;
  final SharpnessMeasure measure;

  /// Windows of a video of [length], in order.
  Stream<SampleWindow> sample(String path, Duration length) async* {
    for (var start = Duration.zero; start < length; start += window) {
      SampledFrame? best;
      for (final at in _candidateTimes(start, length)) {
        final jpeg = await source.frameAt(path, at);
        if (jpeg == null) continue;
        final sharp = await measure(jpeg);
        if (best == null || sharp > best.sharpness) {
          best = SampledFrame(at, jpeg, sharp);
        }
      }
      yield SampleWindow(
        start,
        best != null && best.sharpness >= minSharpness ? best : null,
      );
    }
  }

  List<Duration> _candidateTimes(Duration start, Duration length) {
    final times = [
      for (var i = 0; i < candidates; i++)
        start + window * ((i + 0.5) / candidates),
    ].where((t) => t < length).toList();
    return times.isEmpty ? [start] : times;
  }
}

Future<double> _measureInIsolate(Uint8List jpeg) =>
    Isolate.run(() => jpegSharpness(jpeg));

/// Sharpness of a JPEG at 320 px on its longer side (variance of the
/// Laplacian, higher is sharper). Zero when it cannot be decoded.
double jpegSharpness(Uint8List jpeg) {
  final img.Image? image;
  try {
    image = img.decodeJpg(jpeg);
  } on img.ImageException {
    return 0;
  }
  if (image == null) return 0;
  return sharpness(GrayImage.fromImage(image));
}

/// Runs of blurry windows at least [minLength] long, merged.
List<BlurryStretch> blurryStretches(
  List<SampleWindow> windows,
  Duration window, {
  Duration minLength = const Duration(seconds: 1),
}) {
  final stretches = <BlurryStretch>[];
  Duration? start;
  Duration? end;
  void close() {
    final from = start, to = end;
    if (from != null && to != null && to - from >= minLength) {
      stretches.add(BlurryStretch(from, to));
    }
    start = null;
  }

  for (final w in windows) {
    if (!w.blurry) {
      close();
      continue;
    }
    if (start != null && w.start != end) close();
    start ??= w.start;
    end = w.start + window;
  }
  close();
  return stretches;
}
