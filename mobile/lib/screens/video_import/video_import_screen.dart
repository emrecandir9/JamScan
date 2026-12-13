import '../library/library_feedback.dart';

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../models/album.dart';
import '../../models/library.dart';
import '../../routing/app_navigation.dart';
import '../../routing/app_routes.dart';
import '../../services/camera_capture_service.dart';
import '../../state/video_import_session.dart';
import '../../widgets/album_art.dart';
import '../../widgets/common.dart';
import '../library/list_dialogs.dart';
import '../scan/scan_flow_screen.dart';
import 'import_selection.dart';
import 'what_we_saw_screen.dart';

const _missingMessage =
    "Don't see a record? It may not be in our database yet, "
    'or it went by too fast.';

/// Video import: finds every record in a shelf video, then lets the user
/// tick the ones to add to a collection as owned vinyl.
class VideoImportScreen extends StatefulWidget {
  const VideoImportScreen({super.key, required this.path});

  /// The picked video file.
  final String path;

  @override
  State<VideoImportScreen> createState() => _VideoImportScreenState();
}

/// Picker value that opens the new-collection dialog.
const _newCollection = '__new_collection__';

class _VideoImportScreenState extends State<VideoImportScreen> {
  late final AppDependencies _deps;
  late final VideoImportSession _session;
  final _selection = ImportSelection();
  final Map<String, GlobalKey> _rowKeys = {};
  String? _targetId;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _deps = AppScope.of(context);
    _session = _deps.newVideoImport();
    unawaited(_session.start(widget.path));
  }

  @override
  void dispose() {
    _session.dispose();
    super.dispose();
  }

  bool get _running => _session.phase == VideoImportPhase.running;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_session, _deps.library]),
      builder: (context, _) {
        final target = _target();
        return PopScope(
          canPop: !_running,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) unawaited(_confirmStop());
          },
          child: Scaffold(
            key: const Key('videoImport.screen'),
            appBar: AppBar(title: const Text('Import a shelf video')),
            body: switch (_session.phase) {
              VideoImportPhase.idle ||
              VideoImportPhase.running => _buildProgress(),
              VideoImportPhase.tooLong => _buildMessage(
                'This video is longer than 2 minutes. '
                'Trim it or film your shelf in parts.',
              ),
              VideoImportPhase.unreadable => _buildMessage(
                'Could not read this video.',
              ),
              VideoImportPhase.unavailable => _buildMessage(
                "Can't reach the recognition service. "
                'Check your connection and try again.',
              ),
              VideoImportPhase.done => _buildResults(target),
            },
            bottomNavigationBar: _session.phase == VideoImportPhase.done
                ? _buildBottomBar(target)
                : null,
          ),
        );
      },
    );
  }

  // Progress -------------------------------------------------------------

  Widget _buildProgress() {
    final found = _session.records;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Looking for records… ${found.length} found',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: _session.progress),
          const SizedBox(height: 16),
          Expanded(
            child: GridView.extent(
              maxCrossAxisExtent: 88,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              children: [
                for (final record in found) _RecordArt(record, size: 88),
              ],
            ),
          ),
          OutlinedButton(onPressed: _confirmStop, child: const Text('Cancel')),
        ],
      ),
    );
  }

  Future<void> _confirmStop() async {
    if (!_running) return;
    final count = _session.records.length;
    final review = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Stop and review the $count found so far?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Discard'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Review'),
          ),
        ],
      ),
    );
    if (!mounted || review == null || !_running) return;
    _session.cancel();
    if (!review) Navigator.of(context).pop();
  }

  Widget _buildMessage(String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Back'),
            ),
          ],
        ),
      ),
    );
  }

  // Results --------------------------------------------------------------

  AlbumList? _target() {
    final collections = _deps.library.listsOf(ListKind.collection);
    if (collections.isEmpty) return null;
    return collections.firstWhere(
      (list) => list.id == _targetId,
      orElse: () => collections.first,
    );
  }

  /// Owned in [target]. A record only wanted there (a ghost) can still be
  /// added, which makes it owned.
  bool _alreadyIn(AlbumList? target, FoundRecord record) =>
      target?.entries.any(
        (e) => e.album.id == record.releaseId && !e.isGhost,
      ) ??
      false;

  List<FoundRecord> _addable(AlbumList? target) =>
      _session.records.where((r) => !_alreadyIn(target, r)).toList();

  List<FoundRecord> _ticked(AlbumList? target) => [
    for (final r in _session.records)
      if (_selection.isTicked(r.releaseId, alreadyIn: _alreadyIn(target, r))) r,
  ];

  Widget _buildResults(AlbumList? target) {
    final records = _session.records;
    if (records.isEmpty) {
      return ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            'No records found',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          const Text(_missingMessage, textAlign: TextAlign.center),
          const SizedBox(height: 4),
          const Text(
            'Try filming closer and slower.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          _buildHelpButtons(),
          ..._buildProblems(),
        ],
      );
    }

    final addable = _addable(target);
    final allTicked =
        addable.isNotEmpty && _ticked(target).length == addable.length;
    return ListView(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  records.length == 1
                      ? '1 record found'
                      : '${records.length} records found',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              TextButton(
                key: const Key('videoImport.selectAll'),
                onPressed: addable.isEmpty
                    ? null
                    : () => setState(() {
                        if (allTicked) {
                          _selection.clear(addable.map((r) => r.releaseId));
                        } else {
                          _selection.selectAll();
                        }
                      }),
                child: Text(allTicked ? 'Clear' : 'Select all'),
              ),
            ],
          ),
        ),
        for (final record in records) _buildRow(record, target),
        const Divider(),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(_missingMessage),
              const SizedBox(height: 8),
              _buildHelpButtons(),
              ..._buildProblems(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRow(FoundRecord record, AlbumList? target) {
    final album = record.album;
    final alreadyIn = _alreadyIn(target, record);
    final ticked = _selection.isTicked(record.releaseId, alreadyIn: alreadyIn);
    final details = album.year > 0
        ? '${album.artist} · ${album.year}'
        : album.artist;
    return KeyedSubtree(
      key: _rowKeys.putIfAbsent(record.releaseId, GlobalKey.new),
      child: _buildTile(record, album, alreadyIn, ticked, details, target),
    );
  }

  Widget _buildTile(
    FoundRecord record,
    Album album,
    bool alreadyIn,
    bool ticked,
    String details,
    AlbumList? target,
  ) {
    return ListTile(
      key: Key('videoImport.row.${record.releaseId}'),
      enabled: !alreadyIn,
      leading: _RecordArt(record),
      title: Text(album.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        alreadyIn ? 'Already in ${target!.name}' : details,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: alreadyIn ? null : () => _toggle(record),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Album details',
            icon: const Icon(Icons.info_outline),
            onPressed: () => AppNav.openAlbum(context, album),
          ),
          Checkbox(
            value: ticked,
            onChanged: alreadyIn ? null : (_) => _toggle(record),
          ),
        ],
      ),
    );
  }

  void _toggle(FoundRecord record) {
    setState(() => _selection.toggle(record.releaseId));
  }

  Widget _buildHelpButtons() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          key: const Key('videoImport.whatWeSaw'),
          onPressed: _session.frames.isEmpty ? null : _openWhatWeSaw,
          icon: const Icon(Icons.movie_outlined),
          label: const Text('What we saw'),
        ),
        OutlinedButton.icon(
          onPressed: _scanIt,
          icon: const Icon(Icons.photo_camera_outlined),
          label: const Text('Scan it'),
        ),
        OutlinedButton.icon(
          onPressed: () => _search(),
          icon: const Icon(Icons.search),
          label: const Text('Search'),
        ),
      ],
    );
  }

  List<Widget> _buildProblems() => [
    for (final problem in _session.problems)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          children: [
            const Icon(Icons.warning_amber_outlined, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${_clock(problem.start)} to ${_clock(problem.end)} '
                '${problem.kind == ProblemKind.blurry ? 'was too blurry' : "couldn't be checked"}',
              ),
            ),
          ],
        ),
      ),
  ];

  /// Opens "what we saw"; a tapped outline scrolls the list to its record.
  Future<void> _openWhatWeSaw() async {
    final releaseId = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => WhatWeSawScreen(session: _session)),
    );
    if (!mounted || releaseId == null) return;
    final row = _rowKeys[releaseId]?.currentContext;
    if (row != null && row.mounted) {
      await Scrollable.ensureVisible(
        row,
        alignment: 0.3,
        duration: const Duration(milliseconds: 250),
      );
    }
  }

  Future<void> _scanIt() async {
    final shot = await _deps.camera.capture();
    if (!mounted || shot.status != CameraCaptureStatus.captured) return;
    final outcome = await AppNav.identify(context, imagePath: shot.photo!.path);
    if (!mounted || outcome == null) return;
    switch (outcome.action) {
      case ScanFlowAction.matched:
        _addExtra(outcome.album!);
      case ScanFlowAction.searchManually:
        await _search(afterFailedScan: true, photoPath: shot.photo!.path);
      case ScanFlowAction.retake:
        await _scanIt();
    }
  }

  Future<void> _search({
    bool afterFailedScan = false,
    String? photoPath,
  }) async {
    final album = await AppNav.search(
      context,
      afterFailedScan: afterFailedScan,
      referenceImagePath: photoPath,
    );
    if (!mounted || album == null) return;
    _addExtra(album);
  }

  void _addExtra(Album album) {
    if (!_session.addExtra(album)) {
      showAppSnackBar(
        ScaffoldMessenger.of(context),
        '${album.title} is already in the list',
      );
    }
  }

  // Bottom bar -----------------------------------------------------------

  Widget _buildBottomBar(AlbumList? target) {
    if (_deps.library.isLoading || _deps.library.error != null) {
      return LibraryStatus(library: _deps.library);
    }
    final collections = _deps.library.listsOf(ListKind.collection);
    final ticked = _ticked(target);
    final label = addButtonLabel(
      ticked: ticked.length,
      addable: _addable(target).length,
    );
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Text('Into:'),
                const SizedBox(width: 12),
                if (target == null)
                  TextButton(
                    onPressed: _createCollection,
                    child: const Text('Create collection'),
                  )
                else
                  Expanded(
                    child: DropdownButton<String>(
                      key: const Key('videoImport.target'),
                      isExpanded: true,
                      value: target.id,
                      items: [
                        for (final list in collections)
                          DropdownMenuItem(
                            value: list.id,
                            child: Text(list.name),
                          ),
                        const DropdownMenuItem(
                          value: _newCollection,
                          child: Text('New collection…'),
                        ),
                      ],
                      onChanged: (id) => id == _newCollection
                          ? _createCollection()
                          : setState(() => _targetId = id),
                    ),
                  ),
              ],
            ),
            FilledButton(
              key: const Key('videoImport.add'),
              onPressed: target == null || ticked.isEmpty
                  ? null
                  : () => _add(target, ticked),
              child: Text(label),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _createCollection() async {
    // The dialog creates the list and returns its id.
    final id = await showListNameDialog(
      context,
      kind: ListKind.collection,
      lockKind: true,
    );
    if (!mounted || id == null) return;
    setState(() => _targetId = id);
  }

  Future<void> _add(AlbumList target, List<FoundRecord> ticked) async {
    final alreadyThere = _session.records
        .where((r) => _alreadyIn(target, r))
        .length;
    final result = await libraryAction(
      context,
      () => _deps.library.addAlbums(
        listId: target.id,
        albums: [for (final r in ticked) r.album],
        format: MediaFormat.vinyl,
      ),
    );
    if (!mounted || result == null) return;
    final added = result.transferred;
    final skipped = alreadyThere + result.skipped;
    final message = StringBuffer(
      'Added $added ${added == 1 ? 'record' : 'records'} to ${target.name}',
    );
    if (skipped > 0) {
      message.write(
        ' · $skipped ${skipped == 1 ? 'was' : 'were'} already there',
      );
    }
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    navigator.pop();
    unawaited(
      navigator.pushNamed<void>(
        AppRoutes.listDetail,
        arguments: ListDetailArgs(target.id),
      ),
    );
    showAppSnackBar(messenger, message.toString());
  }
}

/// The catalogue cover when there is one, otherwise the cover cut out of
/// the video.
class _RecordArt extends StatelessWidget {
  const _RecordArt(this.record, {this.size = 56});

  final FoundRecord record;
  final double size;

  @override
  Widget build(BuildContext context) {
    final crop = record.crop;
    if (record.album.coverUrl == null && crop != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Image.memory(crop, width: size, height: size, fit: BoxFit.cover),
      );
    }
    return AlbumArt(album: record.album, size: size);
  }
}

String _clock(Duration d) {
  final seconds = d.inSeconds;
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}
