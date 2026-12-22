import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../models/album.dart';
import '../../routing/app_navigation.dart';
import '../../state/preview_player.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common.dart';
import '../../widgets/formatting.dart';

/// Dark card shown over the camera once an album is identified.
///
/// 10a: swipeable preview of the top tracks, auto-playing the first.
/// 10b: no previews available.
/// 10c: all top tracks, expanded from "All tracks".
///
/// Compact since S3-01, so the camera stays usable while a preview plays:
/// title, artist and format on top, one preview row, then the add and
/// wishlist buttons with a small "Learn more". The heart is filled while
/// the album is in the wishlist. The card closes with the X button or by
/// swiping it down.
class ResultCard extends StatefulWidget {
  const ResultCard({
    super.key,
    required this.album,
    required this.onAdd,
    required this.onWishlist,
    required this.onClose,
  });

  final Album album;
  final VoidCallback onAdd;
  final VoidCallback onWishlist;
  final VoidCallback onClose;

  /// A downward swipe longer than this, or a fast fling, closes the card.
  static const closeDistance = 72.0;
  static const closeVelocity = 600.0;

  @override
  State<ResultCard> createState() => _ResultCardState();
}

class _ResultCardState extends State<ResultCard> {
  final PageController _pages = PageController();
  bool _expanded = false;

  /// How far the card is dragged down, while the user swipes it.
  double _drag = 0;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _onPageChanged(PreviewPlayer player, List<Track> tracks, int index) {
    if (player.wantsPlay) {
      player.play(widget.album, tracks[index]);
    }
  }

  void _onDragUpdate(DragUpdateDetails details) {
    setState(() => _drag = (_drag + details.delta.dy).clamp(0.0, 400.0));
  }

  void _onDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (_drag > ResultCard.closeDistance ||
        velocity > ResultCard.closeVelocity) {
      widget.onClose();
      return;
    }
    setState(() => _drag = 0);
  }

  @override
  Widget build(BuildContext context) {
    final deps = AppScope.of(context);
    final player = deps.player;
    final album = widget.album;
    final tracks = album.topTracks;

    return GestureDetector(
      key: const Key('scan.resultCard'),
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      child: Transform.translate(
        offset: Offset(0, _drag),
        child: Opacity(
          opacity: (1 - _drag / 300).clamp(0.3, 1.0),
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 12),
            padding: const EdgeInsets.fromLTRB(16, 6, 8, 4),
            decoration: BoxDecoration(
              color: AppColors.inkDeep,
              borderRadius: BorderRadius.circular(20),
            ),
            child: ListenableBuilder(
              listenable: Listenable.merge([player, deps.library]),
              builder: (context, _) => _buildContent(
                player,
                album,
                tracks,
                inWishlist:
                    deps.library.wishlist?.containsAlbum(album.id) ?? false,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(
    PreviewPlayer player,
    Album album,
    List<Track> tracks, {
    required bool inWishlist,
  }) {
    final Widget previews;
    if (tracks.isEmpty) {
      previews = const Padding(
        padding: EdgeInsets.only(right: 8),
        child: _NoPreviews(),
      );
    } else if (_expanded) {
      previews = Flexible(
        child: Padding(
          padding: const EdgeInsets.only(right: 8),
          child: _TrackList(
            album: album,
            tracks: tracks,
            player: player,
            onCollapse: () => setState(() => _expanded = false),
          ),
        ),
      );
    } else {
      previews = Padding(
        padding: const EdgeInsets.only(right: 8),
        child: _PreviewPager(
          album: album,
          tracks: tracks,
          player: player,
          controller: _pages,
          onPageChanged: (index) => _onPageChanged(player, tracks, index),
          onExpand: () => setState(() => _expanded = true),
        ),
      );
    }
    final ownsPlayer = player.album?.id == album.id;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Grab handle: the card can be swiped down to close it.
        Center(
          child: Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(right: 8, bottom: 6),
            decoration: BoxDecoration(
              color: AppColors.cameraControl,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    album.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    album.artistYearFormat,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppColors.onDarkSecondary,
                      fontSize: 14,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              key: const Key('scan.closeResult'),
              tooltip: 'Close',
              onPressed: widget.onClose,
              icon: const Icon(Icons.close, color: Colors.white),
            ),
          ],
        ),
        const SizedBox(height: 8),
        previews,
        if (ownsPlayer && player.error != null)
          Row(
            children: [
              Expanded(
                child: Text(
                  player.error!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                onPressed: () => player.play(album, player.track!),
                child: const Text('Retry'),
              ),
            ],
          ),
        // Save buttons under the preview, so the title has the full width.
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 4),
          child: Row(
            children: [
              CircleIconButton(
                icon: Icons.add,
                tooltip: 'Add to collection',
                onDark: true,
                compact: true,
                onPressed: widget.onAdd,
              ),
              const SizedBox(width: 8),
              CircleIconButton(
                key: const Key('scan.wishlist'),
                icon: inWishlist ? Icons.favorite : Icons.favorite_border,
                tooltip: inWishlist
                    ? 'Remove from wishlist'
                    : 'Add to wishlist',
                onDark: true,
                compact: true,
                onPressed: widget.onWishlist,
              ),
              const Spacer(),
              TextButton(
                onPressed: () => AppNav.openAlbum(context, album),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  textStyle: const TextStyle(fontSize: 13),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Learn more'),
                    Icon(Icons.chevron_right, size: 18),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One preview row; swipe sideways for the next track.
class _PreviewPager extends StatelessWidget {
  const _PreviewPager({
    required this.album,
    required this.tracks,
    required this.player,
    required this.controller,
    required this.onPageChanged,
    required this.onExpand,
  });

  final Album album;
  final List<Track> tracks;
  final PreviewPlayer player;
  final PageController controller;
  final ValueChanged<int> onPageChanged;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    // "All tracks" sits outside the pager, so focusing it can never scroll
    // to another track.
    return SizedBox(
      height: 60,
      child: Row(
        children: [
          Expanded(
            child: PageView.builder(
              controller: controller,
              itemCount: tracks.length,
              onPageChanged: onPageChanged,
              itemBuilder: (context, index) => Padding(
                padding: const EdgeInsets.only(right: 4),
                child: _PreviewTile(
                  album: album,
                  track: tracks[index],
                  index: index,
                  total: tracks.length,
                  player: player,
                ),
              ),
            ),
          ),
          IconButton(
            key: const Key('scan.allTracks'),
            tooltip: 'All tracks',
            onPressed: onExpand,
            icon: const Icon(Icons.queue_music, color: Colors.white),
          ),
        ],
      ),
    );
  }
}

class _PreviewTile extends StatelessWidget {
  const _PreviewTile({
    required this.album,
    required this.track,
    required this.index,
    required this.total,
    required this.player,
  });

  final Album album;
  final Track track;
  final int index;
  final int total;
  final PreviewPlayer player;

  @override
  Widget build(BuildContext context) {
    final current = player.isCurrent(album, track);
    final playing = current && player.wantsPlay;
    final parts = ['Preview ${index + 1} of $total'];
    if (track.popularityRank == 1) {
      parts.add('Popular');
    }
    if (current && player.isLoading) {
      parts.add('loading');
    } else if (player.isPlayingTrack(album, track)) {
      parts.add(Formatting.duration(player.position));
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
      decoration: BoxDecoration(
        color: AppColors.darkTile,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          IconButton(
            tooltip: playing ? 'Pause preview' : 'Play preview',
            onPressed: () => player.toggle(album, track),
            icon: Icon(
              playing ? Icons.pause : Icons.play_arrow,
              color: AppColors.inkDeep,
              size: 22,
            ),
            style: IconButton.styleFrom(
              backgroundColor: Colors.white,
              fixedSize: const Size(38, 38),
              minimumSize: const Size(38, 38),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  track.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  parts.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.onDarkSecondary,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: current ? player.progress : 0,
                    minHeight: 2,
                    color: Colors.white,
                    backgroundColor: AppColors.cameraControl,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _TrackList extends StatelessWidget {
  const _TrackList({
    required this.album,
    required this.tracks,
    required this.player,
    required this.onCollapse,
  });

  final Album album;
  final List<Track> tracks;
  final PreviewPlayer player;
  final VoidCallback onCollapse;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: AppColors.darkTile,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: const Key('scan.collapseTracks'),
            onTap: onCollapse,
            borderRadius: BorderRadius.circular(16),
            child: const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Available previews',
                      style: TextStyle(
                        color: AppColors.onDarkSecondary,
                        fontSize: 15,
                      ),
                    ),
                  ),
                  Icon(Icons.keyboard_arrow_up, color: Colors.white),
                ],
              ),
            ),
          ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.only(bottom: 8),
              itemCount: tracks.length,
              itemBuilder: (context, index) {
                final track = tracks[index];
                final current = player.isCurrent(album, track);
                final playing =
                    player.isCurrent(album, track) && player.wantsPlay;
                return Container(
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: current ? const Color(0xFF444444) : null,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 26,
                        child: Text(
                          track.popularityRank == null
                              ? track.position
                              : '#${track.popularityRank}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: AppColors.onDarkSecondary,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 17,
                          ),
                        ),
                      ),
                      Text(
                        Formatting.duration(track.duration),
                        style: const TextStyle(
                          color: AppColors.onDarkSecondary,
                          fontSize: 14,
                        ),
                      ),
                      IconButton(
                        tooltip: playing
                            ? 'Pause ${track.title}'
                            : 'Play ${track.title}',
                        onPressed: () => player.toggle(album, track),
                        icon: Icon(
                          playing ? Icons.pause : Icons.play_arrow,
                          color: playing ? AppColors.inkDeep : Colors.white,
                        ),
                        style: IconButton.styleFrom(
                          backgroundColor: playing ? Colors.white : null,
                          side: const BorderSide(color: Colors.white),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _NoPreviews extends StatelessWidget {
  const _NoPreviews();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: AppColors.darkTile,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_rounded, color: Colors.white),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'No previews for this album',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Album information is still available',
                      style: TextStyle(
                        color: AppColors.onDarkSecondary,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
