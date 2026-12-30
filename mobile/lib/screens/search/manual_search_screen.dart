import '../history/history_feedback.dart';
import '../../state/history_store.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../models/album.dart';
import '../../routing/app_routes.dart';
import '../../services/catalog_service.dart';
import '../../services/catalogue_api.dart';
import '../../state/shell_controller.dart';
import '../../theme/app_theme.dart';
import '../../widgets/album_art.dart';
import '../../widgets/common.dart';
import '../../widgets/taskbars.dart';

/// Manual search by title or artist (08a results, 08b no results / error).
///
/// Pops with the selected release, which the camera page then shows.
class ManualSearchScreen extends StatefulWidget {
  const ManualSearchScreen({super.key, required this.args});

  final ManualSearchArgs args;

  @override
  State<ManualSearchScreen> createState() => _ManualSearchScreenState();
}

class _ManualSearchScreenState extends State<ManualSearchScreen> {
  late final TextEditingController _query = TextEditingController(
    text: widget.args.initialQuery,
  );
  MediaFormat? _format;
  List<Album>? _results;
  bool _loading = false;
  int _request = 0;
  HistoryScope? _resultsScope;

  @override
  void initState() {
    super.initState();
    final initial = widget.args.initialQuery;
    if (initial.trim().isNotEmpty) {
      _loading = true;
      // Runs after the first frame, so the search may call setState.
      scheduleMicrotask(() => _search(initial));
    }
  }

  @override
  void dispose() {
    _typing?.cancel();
    _query.dispose();
    super.dispose();
  }

  /// Pending search while the user is still typing.
  Timer? _typing;

  /// Searches once typing pauses for the catalogue's
  /// [CatalogService.typingDelay], so a real catalogue gets one request per
  /// pause instead of one per keystroke. Enter, retry and clearing still
  /// search at once.
  void _onTyped(String text) {
    _typing?.cancel();
    final delay = AppScope.of(context).catalog.typingDelay;
    if (delay == Duration.zero || text.trim().isEmpty) {
      _search(text);
      return;
    }
    // Results still in flight are for older text.
    _request++;
    setState(() => _loading = true);
    _typing = Timer(delay, () => _search(text));
  }

  Future<void> _search(String text) async {
    _typing?.cancel();
    final request = ++_request;
    final query = text.trim();
    if (query.isEmpty) {
      setState(() {
        _results = null;
        _loading = false;
      });
      return;
    }

    setState(() => _loading = true);
    final catalog = AppScope.of(context).catalog;
    final scope = AppScope.of(context).history.capture();
    final messenger = ScaffoldMessenger.of(context);
    try {
      final results = await catalog.search(query);
      if (!mounted || request != _request) return;
      setState(() {
        _results = results;
        _resultsScope = scope;
        _loading = false;
      });
    } on CatalogUnavailableException {
      if (!mounted || request != _request) return;
      setState(() => _loading = false);
      showAppSnackBar(
        messenger,
        "Discogs isn't responding.",
        actionLabel: 'RETRY',
        onAction: () => _search(_query.text),
      );
    }
  }

  void _clear() {
    _query.clear();
    _search('');
  }

  /// True while the selected hit's details load; further taps are ignored.
  bool _opening = false;

  /// Search hits carry only artist, title, year, format and cover, so the
  /// full details (tracklist, previews, pressing) are loaded before the
  /// camera page shows the album. If they cannot be loaded the partial
  /// album is shown.
  Future<void> _select(Album album) async {
    if (_opening) return;
    final deps = AppScope.of(context);
    final query = _query.text.trim();
    final scope = _resultsScope ?? deps.history.capture();
    setState(() => _opening = true);
    final full = await deps.releaseDetails.complete(album);
    if (!mounted) return;
    await historyAction(
      context,
      () => deps.history.recordSearch(
        query,
        full,
        afterFailedScan: widget.args.afterFailedScan,
        scope: scope,
      ),
    );
    if (!mounted) return;
    final photo = widget.args.referenceImagePath;
    // Only signed-in profiles offer covers (S4-06); guests just get the album.
    if (widget.args.afterFailedScan && photo != null && deps.auth.isSignedIn) {
      _offerCover(deps, full, photo);
    }
    setState(() => _opening = false);
    Navigator.of(context).pop(full);
  }

  /// Sends the photo that was not recognised with the album the user
  /// picked. The server adds the album's cover to recognition only if it
  /// finds that cover in the photo (S3-06) and adds it at the next daily
  /// update (S4-06). Runs in the background: the
  /// picked album is shown at once either way.
  void _offerCover(AppDependencies deps, Album album, String photo) {
    final messenger = ScaffoldMessenger.of(context);
    unawaited(
      deps.catalogueAdditions.suggest(album.id, photo).then((status) {
        if (status == AdditionStatus.queued) {
          showAppSnackBar(
            messenger,
            'Thanks! ${album.title} will be recognised after the next '
            'catalogue update.',
          );
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final query = _query.text.trim();
    final results = _results;
    final filtered = results
        ?.where((album) => _format == null || album.format == _format)
        .toList();

    final Widget body;
    if (query.isEmpty) {
      body = const EmptyState(
        icon: Icons.search,
        title: 'Search for an album',
        message: 'Type the album title, the artist, or both.',
      );
    } else if (filtered == null) {
      body = const SizedBox.shrink();
    } else if (filtered.isEmpty) {
      body = EmptyState(
        icon: Icons.search,
        title: 'No results for "$query"',
        message:
            'Check the spelling, or try just the artist or just the album '
            'title.',
        actions: [
          OutlinedButton(onPressed: _clear, child: const Text('Clear search')),
        ],
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Text(
              filtered.length == 1
                  ? '1 result from Discogs'
                  : '${filtered.length} results from Discogs',
              style: theme.textTheme.bodyLarge?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ),
          for (final album in filtered)
            _ResultRow(album: album, onTap: _select),
        ],
      );
    }

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 16, 8),
              child: Row(
                children: [
                  const BackButton(),
                  Expanded(
                    child: TextField(
                      key: const Key('search.field'),
                      controller: _query,
                      autofocus: widget.args.initialQuery.isEmpty,
                      textInputAction: TextInputAction.search,
                      onChanged: _onTyped,
                      onSubmitted: _search,
                      decoration: AppInputs.search(
                        'Album title or artist',
                        suffixIcon: query.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear search',
                                icon: const Icon(Icons.close),
                                onPressed: _clear,
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  _FormatChip(
                    label: 'All',
                    selected: _format == null,
                    onSelected: () => setState(() => _format = null),
                  ),
                  _FormatChip(
                    label: 'Vinyl',
                    selected: _format == MediaFormat.vinyl,
                    onSelected: () =>
                        setState(() => _format = MediaFormat.vinyl),
                  ),
                  _FormatChip(
                    label: 'CD',
                    selected: _format == MediaFormat.cd,
                    onSelected: () => setState(() => _format = MediaFormat.cd),
                  ),
                ],
              ),
            ),
            if (widget.args.referenceImagePath case final path?)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: Image.file(
                        File(path),
                        key: const Key('search.reference'),
                        width: 64,
                        height: 64,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) =>
                            const SizedBox(width: 64, height: 64),
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Expanded(
                      child: Text('Search for the cover in this picture.'),
                    ),
                  ],
                ),
              ),
            SizedBox(
              height: 4,
              child: _loading || _opening
                  ? const LinearProgressIndicator(minHeight: 2)
                  : null,
            ),
            Expanded(child: body),
          ],
        ),
      ),
      bottomNavigationBar: const MainTaskbar(current: AppTab.scan),
    );
  }
}

class _FormatChip extends StatelessWidget {
  const _FormatChip({
    required this.label,
    required this.selected,
    required this.onSelected,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => onSelected(),
      ),
    );
  }
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.album, required this.onTap});

  final Album album;
  final ValueChanged<Album> onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: () => onTap(album),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
        child: Row(
          children: [
            AlbumArt(album: album, size: 60),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    album.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    album.artistYearFormat,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right),
          ],
        ),
      ),
    );
  }
}
