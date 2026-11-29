// Replays shop videos through video import against a real server.
//
//   cd backend && uv run python scripts/extract_video_frames.py \
//       ~/Downloads/IMG_6445.MOV --output ../mobile/build/video_frames
//   cd mobile && JAMSCAN_API_URL=http://127.0.0.1:8001/ \
//       flutter test test/state/video_import_replay_test.dart
//
// Set JAMSCAN_REPLAY_OUT=<folder> to save each found record's crop there.
// Skips itself when the frames or the server URL are missing. A clip folder
// may hold `expected.txt` (one Discogs release id per line) to check
// against; otherwise the found albums are only printed.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/release_details_service.dart';
import 'package:jamscan/state/video_import_session.dart';
import 'package:jamscan/vision/video_sampler.dart';

import '../support/directory_video_frames.dart';

void main() {
  final root = Directory('build/video_frames');
  final url = Platform.environment['JAMSCAN_API_URL'];
  final skip = !root.existsSync()
      ? 'no frames in build/video_frames'
      : url == null
      ? 'JAMSCAN_API_URL not set'
      : null;
  final clips = root.existsSync()
      ? (root.listSync().whereType<Directory>().toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      : <Directory>[];
  final minSharpness = double.tryParse(
    Platform.environment['JAMSCAN_MIN_SHARPNESS'] ?? '',
  );
  final candidates = int.tryParse(
    Platform.environment['JAMSCAN_CANDIDATES'] ?? '',
  );

  for (final clip in clips) {
    final name = clip.uri.pathSegments.where((s) => s.isNotEmpty).last;
    test('replay $name', skip: skip, timeout: const Timeout.factor(20), () async {
      final frames = DirectoryVideoFrames(clip);
      final session = VideoImportSession(
        frames: frames,
        api: HttpFrameScanApi(Uri.parse(url!)),
        details: const BasicReleaseDetails(),
        sampler: VideoSampler(
          frames,
          minSharpness: minSharpness ?? 30,
          candidates: candidates ?? 2,
        ),
      );
      final watch = Stopwatch()..start();
      await session.start(name);
      watch.stop();

      final found = [
        for (final r in session.records) '${r.releaseId} ${r.album.title}',
      ];
      final blurry = session.frames.where((f) => f.blurry).length;
      // ignore: avoid_print
      print(
        '$name: ${session.phase.name}, ${found.length} found in '
        '${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} s, '
        '${session.frames.length} windows, $blurry blurry\n'
        '  ${found.join('\n  ')}\n'
        '  problems: ${[for (final p in session.problems) '${p.kind.name} ${p.start.inMilliseconds}-${p.end.inMilliseconds}'].join(', ')}',
      );

      final out = Platform.environment['JAMSCAN_REPLAY_OUT'];
      if (out != null) {
        Directory(out).createSync(recursive: true);
        for (final r in session.records) {
          final crop = r.crop;
          if (crop != null) {
            File('$out/${name}__${r.releaseId}.jpg').writeAsBytesSync(crop);
          }
        }
      }

      expect(session.phase, VideoImportPhase.done);
      final expectedFile = File('${clip.path}/expected.txt');
      if (expectedFile.existsSync()) {
        final expected = expectedFile
            .readAsLinesSync()
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .toSet();
        final wrong = session.records
            .map((r) => r.releaseId)
            .where((id) => !expected.contains(id))
            .toList();
        expect(wrong, isEmpty, reason: 'albums not in the clip');
      }
      session.dispose();
    });
  }
}
