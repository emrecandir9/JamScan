import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'frame_quality.dart';
import 'geometry.dart';
import 'gray_image.dart';

/// Longer side of photos sent to `POST /scans`. The server scales frames to
/// 960 px before matching, so a larger photo only takes longer to upload.
const scanSide = 960;

/// A photo or gallery image ready for whole-frame recognition.
class PreparedPhoto {
  const PreparedPhoto({required this.jpeg, required this.quality});

  /// Upright JPEG, at most [scanSide] pixels on its longer side.
  final Uint8List jpeg;

  /// Measured in the centre of the photo, where the user framed the cover.
  final CoverQuality quality;

  /// Too blurry or too dark to expect a match, by the limits of the live
  /// capture hints.
  bool get isPoor => quality.sharpness < 30 || quality.highlights < 60;
}

/// Thrown when the bytes are not a readable image.
class UnreadableImageException implements Exception {
  const UnreadableImageException();
}

/// Turns a still image (manual shutter or gallery import) into an upright
/// frame for `POST /scans`, like a live camera frame, and measures how sharp
/// and bright its centre is.
PreparedPhoto preparePhoto(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const UnreadableImageException();
  final photo = _shrink(img.bakeOrientation(decoded), scanSide);

  final small = _shrink(photo, 320);
  final grey = GrayImage(small.width, small.height);
  for (var y = 0; y < small.height; y++) {
    for (var x = 0; x < small.width; x++) {
      grey.pixels[y * small.width + x] = small.getPixel(x, y).luminance.toInt();
    }
  }
  return PreparedPhoto(
    jpeg: img.encodeJpg(photo, quality: 85),
    quality: measureCoverQuality(grey, _centreSquare(small)),
  );
}

/// [image] scaled down so its longer side is at most [side].
img.Image _shrink(img.Image image, int side) {
  final scale = side / math.max(image.width, image.height);
  if (scale >= 1) return image;
  return img.copyResize(
    image,
    width: (image.width * scale).round(),
    height: (image.height * scale).round(),
    interpolation: img.Interpolation.average,
  );
}

/// The largest centred square covering 90 % of the shorter side,
/// normalised to the image.
Quad _centreSquare(img.Image photo) {
  final side = 0.9 * math.min(photo.width, photo.height);
  final w = side / photo.width;
  final h = side / photo.height;
  final left = (1 - w) / 2;
  final top = (1 - h) / 2;
  return Quad([
    Point2(left, top),
    Point2(left + w, top),
    Point2(left + w, top + h),
    Point2(left, top + h),
  ]);
}
