import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../../models/album.dart';
import '../../routing/app_navigation.dart';
import '../../services/frame_scan_api.dart';
import '../../state/video_import_session.dart';
import '../../vision/cover_crop.dart';
import '../../vision/cover_detector.dart';
import '../../vision/geometry.dart';
import '../../vision/gray_image.dart';
import '../../widgets/common.dart';
import '../scan/scan_flow_screen.dart';

/// Frame shape assumed until the real one is known (portrait phone video).
const _defaultAspect = 9 / 16;

/// The kept frames of a video import with the recognised records outlined.
/// Tapping an outline pops with its release id; tapping anywhere else tries
/// to identify the cover there and adds it to the import's list.
class WhatWeSawScreen extends StatefulWidget {
  const WhatWeSawScreen({super.key, required this.session});

  final VideoImportSession session;

  @override
  State<WhatWeSawScreen> createState() => _WhatWeSawScreenState();
}

class _WhatWeSawScreenState extends State<WhatWeSawScreen> {
  late int _selected = _firstInteresting();
  double _aspect = _defaultAspect;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  bool _busy = false;

  List<SeenFrame> get _frames => widget.session.frames;

  int _firstInteresting() {
    final frames = widget.session.frames;
    for (final f in frames) {
      if (widget.session.coversIn(f.index).isNotEmpty) return f.index;
    }
    for (final f in frames) {
      if (!f.blurry) return f.index;
    }
    return 0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveAspect();
  }

  @override
  void dispose() {
    final listener = _listener;
    if (listener != null) _stream?.removeListener(listener);
    super.dispose();
  }

  /// Reads the selected frame's size so taps map onto it correctly.
  void _resolveAspect() {
    final listener = _listener;
    if (listener != null) _stream?.removeListener(listener);
    final jpeg = _frames.isEmpty ? null : _frames[_selected].jpeg;
    if (jpeg == null) return;
    final stream = MemoryImage(jpeg)
        .resolve(createLocalImageConfiguration(context));
    final next = ImageStreamListener((info, _) {
      if (!mounted) return;
      setState(() => _aspect = info.image.width / info.image.height);
    }, onError: (_, _) {});
    stream.addListener(next);
    _stream = stream;
    _listener = next;
  }

  void _select(int index) {
    setState(() => _selected = index);
    _resolveAspect();
  }

  @override
  Widget build(BuildContext context) {
    final frames = _frames;
    return Scaffold(
      appBar: AppBar(title: const Text('What we saw')),
      body: frames.isEmpty
          ? const Center(child: Text('No frames to show.'))
          : Column(
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Text(
                    'Tap a record without an outline to identify it.',
                  ),
                ),
                Expanded(child: Center(child: _buildFrame(frames[_selected]))),
                if (_busy) const LinearProgressIndicator(minHeight: 2),
                SizedBox(height: 96, child: _buildStrip(frames)),
              ],
            ),
    );
  }

  Widget _buildFrame(SeenFrame frame) {
    final jpeg = frame.jpeg;
    if (jpeg == null) {
      return Text('${_clock(frame.at)} was too blurry');
    }
    final covers = widget.session.coversIn(frame.index);
    return AspectRatio(
      aspectRatio: _aspect,
      child: LayoutBuilder(
        builder: (context, box) => GestureDetector(
          key: const Key('whatWeSaw.frame'),
          onTapUp: (details) => _onTap(
            frame,
            covers,
            Offset(
              details.localPosition.dx / box.maxWidth,
              details.localPosition.dy / box.maxHeight,
            ),
          ),
          child: CustomPaint(
            foregroundPainter: _OutlinePainter(covers, _titleOf),
            child: Image.memory(
              jpeg,
              fit: BoxFit.fill,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
            ),
          ),
        ),
      ),
    );
  }

  String _titleOf(ScanCover cover) {
    for (final r in widget.session.records) {
      if (r.releaseId == cover.release.releaseId) return r.album.title;
    }
    return cover.release.title;
  }

  Widget _buildStrip(List<SeenFrame> frames) {
    return ListView.separated(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
      itemCount: frames.length,
      separatorBuilder: (_, _) => const SizedBox(width: 6),
      itemBuilder: (context, i) {
        final frame = frames[i];
        final selected = i == _selected;
        final border = Border.all(
          color: selected
              ? Theme.of(context).colorScheme.primary
              : Colors.transparent,
          width: 2,
        );
        final jpeg = frame.jpeg;
        return GestureDetector(
          onTap: () => _select(i),
          child: Container(
            width: 56,
            decoration: BoxDecoration(border: border),
            child: jpeg == null
                ? ColoredBox(
                    key: const Key('whatWeSaw.blurry'),
                    color: Colors.grey.shade400,
                    child: Center(child: Text(_clock(frame.at))),
                  )
                : Image.memory(
                    jpeg,
                    key: const Key('whatWeSaw.thumb'),
                    fit: BoxFit.cover,
                    cacheWidth: 112,
                    errorBuilder: (_, _, _) =>
                        const ColoredBox(color: Colors.black),
                  ),
          ),
        );
      },
    );
  }

  Future<void> _onTap(
    SeenFrame frame,
    List<ScanCover> covers,
    Offset tap,
  ) async {
    final point = Point2(tap.dx, tap.dy);
    for (final cover in covers) {
      if (pointInPolygon(point, cover.corners)) {
        Navigator.of(context).pop(cover.release.releaseId);
        return;
      }
    }
    if (_busy) return;
    final jpeg = frame.jpeg!;
    setState(() => _busy = true);
    final String? path;
    try {
      path = await _writeCropInIsolate(jpeg, point);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    if (path == null) {
      _message('Could not cut out that part of the frame.');
      return;
    }
    final outcome = await AppNav.identify(context, imagePath: path);
    if (!mounted || outcome == null) return;
    switch (outcome.action) {
      case ScanFlowAction.matched:
        _add(outcome.album!);
      case ScanFlowAction.searchManually:
        final album = await AppNav.search(
          context,
          afterFailedScan: true,
          referenceImagePath: path,
        );
        if (mounted && album != null) _add(album);
      case ScanFlowAction.retake:
        break;
    }
  }

  void _add(Album album) {
    final added = widget.session.addExtra(album);
    _message(
      added
          ? 'Added ${album.title} to the list'
          : '${album.title} is already in the list',
    );
    setState(() {});
  }

  void _message(String text) =>
      showAppSnackBar(ScaffoldMessenger.of(context), text);
}

/// Smallest outline, as a fraction of the frame, taken for a tapped cover;
/// smaller ones are price stickers and labels.
const _minRegionArea = 0.02;

/// Corners (normalised) of the area to identify for a tap at [tap] on
/// [grey], a downsized grey copy of the frame: the smallest cover outline
/// the detector finds around the tap, or else a square as tall as the
/// frame's shorter side, centred on the tap and moved to stay inside.
List<Point2> regionAt(
  GrayImage grey,
  Point2 tap, {
  CoverDetector detector = const CoverDetector(),
}) {
  Quad? best;
  for (final found in detector.detect(grey)) {
    final quad = found.quad;
    if (quad.area < _minRegionArea) continue;
    if (!pointInPolygon(tap, quad.corners)) continue;
    if (best == null || quad.area < best.area) best = quad;
  }
  if (best != null) return best.corners;

  final side = math.min(grey.width, grey.height).toDouble();
  final w = side / grey.width;
  final h = side / grey.height;
  final left = (tap.x - w / 2).clamp(0.0, 1 - w);
  final top = (tap.y - h / 2).clamp(0.0, 1 - h);
  return [
    Point2(left, top),
    Point2(left + w, top),
    Point2(left + w, top + h),
    Point2(left, top + h),
  ];
}

/// Cuts the cover around [tap] out of [jpeg] (see [regionAt]), flattened,
/// and writes it to a temporary file for the identify flow. Null when the
/// frame cannot be decoded.
/// Top level so the isolate closure captures only [jpeg] and [tap], not
/// the screen's state.
Future<String?> _writeCropInIsolate(Uint8List jpeg, Point2 tap) =>
    Isolate.run(() => _writeCrop(jpeg, tap));

String? _writeCrop(Uint8List jpeg, Point2 tap) {
  final img.Image? image;
  try {
    image = img.decodeJpg(jpeg);
  } on img.ImageException {
    return null;
  }
  if (image == null) return null;
  final region = regionAt(GrayImage.fromImage(image), tap);
  final crop = flattenCorners(ImageSource(image), region);
  if (crop == null) return null;
  final dir = Directory.systemTemp.createTempSync('jamscan_crop');
  final file = File('${dir.path}/crop.jpg')
    ..writeAsBytesSync(img.encodeJpg(crop, quality: 90));
  return file.path;
}

class _OutlinePainter extends CustomPainter {
  _OutlinePainter(this.covers, this.titleOf);

  final List<ScanCover> covers;
  final String Function(ScanCover cover) titleOf;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = const Color(0xFF34C759)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    for (final cover in covers) {
      final points = [
        for (final p in cover.corners)
          Offset(p.x * size.width, p.y * size.height),
      ];
      canvas.drawPath(Path()..addPolygon(points, true), stroke);
      final label = TextPainter(
        text: TextSpan(
          text: titleOf(cover),
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            backgroundColor: Color(0xCC000000),
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: size.width);
      final top = points.reduce((a, b) => a.dy < b.dy ? a : b);
      label.paint(canvas, Offset(top.dx, math.max(0, top.dy - label.height)));
    }
  }

  @override
  bool shouldRepaint(_OutlinePainter old) => old.covers != covers;
}

String _clock(Duration d) {
  final seconds = d.inSeconds;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}
