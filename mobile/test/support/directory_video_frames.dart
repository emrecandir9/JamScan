import 'dart:io';
import 'dart:typed_data';

import 'package:jamscan/services/video_frames.dart';

/// Frames extracted by `backend/scripts/extract_video_frames.py`: a folder
/// of `<ms>.jpg` files every [step] plus `duration_ms.txt`. Stands in for
/// the phone's native frame reader in the replay test.
class DirectoryVideoFrames implements VideoFrameSource {
  DirectoryVideoFrames(this.folder, {this.step = 100});

  final Directory folder;
  final int step;

  @override
  Future<Duration?> duration(String path) async {
    final file = File('${folder.path}/duration_ms.txt');
    if (!file.existsSync()) return null;
    return Duration(milliseconds: int.parse(file.readAsStringSync().trim()));
  }

  @override
  Future<Uint8List?> frameAt(
    String path,
    Duration at, {
    int maxSide = 960,
  }) async {
    final slot = (at.inMilliseconds / step).round() * step;
    for (final ms in [slot, slot - step]) {
      final file = File('${folder.path}/$ms.jpg');
      if (file.existsSync()) return file.readAsBytes();
    }
    return null;
  }
}
