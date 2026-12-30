import 'package:flutter/material.dart';

import '../app_scope.dart';
import '../models/album.dart';
import '../services/streaming_service.dart';
import 'common.dart';

class StreamingButtons extends StatefulWidget {
  const StreamingButtons({super.key, required this.album});
  final Album album;

  @override
  State<StreamingButtons> createState() => _StreamingButtonsState();
}

class _StreamingButtonsState extends State<StreamingButtons> {
  MusicProvider? _pending;

  Future<void> _open(MusicProvider provider, {bool search = false}) async {
    if (_pending != null) return;
    final deps = AppScope.of(context);
    final user = deps.auth.user;
    final album = widget.album;
    final service = deps.streaming;
    final messenger = ScaffoldMessenger.of(context);
    bool active() =>
        mounted &&
        widget.album == album &&
        user == deps.auth.user &&
        ModalRoute.of(context)?.isCurrent == true;
    setState(() => _pending = provider);
    try {
      Uri? url;
      String? failure;
      try {
        url = search
            ? service.search(album, provider)
            : await service.resolve(album, provider);
      } catch (_) {
        failure = 'Could not reach ${provider.label}.';
      }
      if (!active()) return;
      if (url == null) {
        showAppSnackBar(
          messenger,
          failure ?? 'No exact album match on ${provider.label}.',
          actionLabel: 'Search',
          onAction: () {
            if (active()) _open(provider, search: true);
          },
        );
      } else if (!await service.open(url) && active()) {
        showAppSnackBar(
          messenger,
          'Could not open ${provider.label}. Check your browser.',
        );
      }
    } finally {
      if (mounted) setState(() => _pending = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final account = AppScope.of(context).streaming.spotify;
    if (widget.album.title.trim().isEmpty ||
        widget.album.artist.trim().isEmpty) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) => Padding(
        padding: const EdgeInsets.only(top: 16),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final provider in MusicProvider.values)
              _button(
                provider,
                search: provider == MusicProvider.spotify && !account.linked,
              ),
          ],
        ),
      ),
    );
  }

  Widget _button(MusicProvider provider, {required bool search}) {
    final busy = _pending == provider;
    return OutlinedButton.icon(
      key: Key('stream.${provider.name}'),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 12),
      ),
      onPressed: _pending == null
          ? () => _open(provider, search: search)
          : null,
      icon: busy
          ? const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(search ? Icons.search : Icons.open_in_new, size: 17),
      label: Text(search ? 'Search Spotify' : provider.label),
    );
  }
}
