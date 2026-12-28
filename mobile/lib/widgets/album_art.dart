import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../data/cover_cache.dart';
import '../models/album.dart';
import '../theme/app_theme.dart';
import 'dashed_border.dart';

/// Album cover: the copy stored on the device when there is one (S3-07),
/// otherwise the Discogs image, otherwise a placeholder (also shown while
/// the image loads or when it fails).
///
/// Each album gets a stable placeholder shade so rows are easy to tell
/// apart. A ghost is drawn as a dashed outline around its faded cover.
class AlbumArt extends StatelessWidget {
  const AlbumArt({
    super.key,
    this.album,
    this.size = 56,
    this.ghost = false,
    this.radius = 4,
  });

  final Album? album;
  final double size;
  final bool ghost;
  final double radius;

  static const _shades = [
    Color(0xFFE4E4E4),
    Color(0xFFD8D8D8),
    Color(0xFFCDCDCD),
    Color(0xFFE9E9E9),
    Color(0xFFDDDDDD),
  ];

  @override
  Widget build(BuildContext context) {
    if (ghost) {
      return _ghost();
    }

    final covers = context
        .getInheritedWidgetOfExactType<AppScope>()
        ?.dependencies
        .covers;
    if (covers == null) {
      return _cover(null);
    }
    // Rebuilt when the stored covers are read at start-up or one is
    // downloaded, so the local copy replaces a failed network image.
    return ListenableBuilder(
      listenable: covers,
      builder: (context, _) => _cover(covers),
    );
  }

  Widget _cover(CoverCache? covers) {
    final placeholder = _placeholder();
    final url = coverImageUrl(album);
    if (url == null) {
      return placeholder;
    }
    final network = Image.network(
      url.toString(),
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      loadingBuilder: (context, child, progress) =>
          progress == null ? child : ExcludeSemantics(child: placeholder),
      errorBuilder: (context, error, stackTrace) =>
          ExcludeSemantics(child: placeholder),
    );
    final file = covers?.fileFor(album);
    final image = file == null
        ? network
        : Image.file(
            file,
            fit: BoxFit.cover,
            excludeFromSemantics: true,
            errorBuilder: (context, error, stackTrace) {
              // A damaged file: drop it so it is downloaded again.
              scheduleMicrotask(() => covers!.evict(album!));
              return network;
            },
          );
    return Semantics(
      label: 'Cover of ${album!.title}',
      image: true,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox.square(dimension: size, child: image),
      ),
    );
  }

  /// A ghost (an album not owned yet) shows its own cover, faded, inside a
  /// dashed outline, so it is recognisable but clearly not owned (S3-01).
  /// Without a cover image it falls back to a faded record icon.
  Widget _ghost() {
    final hasCover = coverImageUrl(album) != null;
    return Semantics(
      label: album == null ? 'Ghost album' : 'Ghost: ${album!.title}',
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(
          foregroundPainter: DashedBorderPainter(
            color: AppColors.textMuted,
            radius: radius,
          ),
          child: hasCover
              ? Opacity(
                  key: const Key('albumArt.ghostCover'),
                  opacity: 0.35,
                  child: ExcludeSemantics(
                    child: AlbumArt(album: album, size: size, radius: radius),
                  ),
                )
              : Center(
                  child: Icon(
                    Icons.album_outlined,
                    size: size * 0.5,
                    color: AppColors.divider,
                  ),
                ),
        ),
      ),
    );
  }

  Widget _placeholder() {
    final id = album?.id ?? '';
    final shade = _shades[id.hashCode.abs() % _shades.length];
    return Semantics(
      label: album == null ? 'Album cover' : 'Cover of ${album!.title}',
      image: true,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: shade,
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Icon(
          Icons.album,
          size: size * 0.45,
          color: AppColors.textMuted.withValues(alpha: 0.6),
        ),
      ),
    );
  }
}

/// The cover image of [album] when it is an HTTPS URL, otherwise null.
Uri? coverImageUrl(Album? album) {
  final uri = Uri.tryParse(album?.coverUrl ?? '');
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
    return null;
  }
  return uri;
}

/// A photo taken or imported by the user, with a placeholder fallback.
class CoverPhoto extends StatelessWidget {
  const CoverPhoto({super.key, this.path, this.album, required this.size});

  final String? path;
  final Album? album;
  final double size;

  @override
  Widget build(BuildContext context) {
    final placeholder = AlbumArt(album: album, size: size, radius: 2);
    final path = this.path;
    if (path == null || !File(path).existsSync()) {
      return placeholder;
    }
    return SizedBox.square(
      dimension: size,
      child: Image.file(
        File(path),
        fit: BoxFit.cover,
        semanticLabel: 'Cover photo',
        errorBuilder: (context, error, stackTrace) => placeholder,
      ),
    );
  }
}

/// Stores [album]'s cover on the device once when this widget appears and
/// marks it as recently viewed (S3-07). Album Details uses it.
class StoreCoverOnOpen extends StatefulWidget {
  const StoreCoverOnOpen({super.key, required this.album, required this.child});

  final Album album;
  final Widget child;

  @override
  State<StoreCoverOnOpen> createState() => _StoreCoverOnOpenState();
}

class _StoreCoverOnOpenState extends State<StoreCoverOnOpen> {
  @override
  void initState() {
    super.initState();
    final covers = context
        .getInheritedWidgetOfExactType<AppScope>()
        ?.dependencies
        .covers;
    if (covers != null) unawaited(covers.ensure(widget.album));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
