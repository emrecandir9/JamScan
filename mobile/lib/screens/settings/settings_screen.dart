import '../history/history_feedback.dart';

import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../models/album.dart';
import '../../theme/app_theme.dart';
import '../../widgets/common.dart';
import '../../widgets/spotify_settings.dart';
import '../library/list_dialogs.dart';
import '../../models/auth_error.dart';

/// Settings (wireframes 23a and 23b, UC-15).
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  Future<void> _editDisplayName(BuildContext context) async {
    final auth = AppScope.of(context).auth;
    final current = auth.user;
    if (current == null) return;

    final messenger = ScaffoldMessenger.of(context);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _DisplayNameDialog(initial: current.displayName),
    );

    if (name == null || !context.mounted) return;
    if (auth.user?.id != current.id) return;

    final error = await auth.updateDisplayName(name);
    if (!context.mounted) return;
    if (error != null) {
      showAppSnackBar(messenger, error.message);
    }
  }

  Future<void> _pickDefaultFormat(BuildContext context) async {
    final settings = AppScope.of(context).settings;
    final format = await showModalBottomSheet<MediaFormat>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final option in MediaFormat.values)
              ListTile(
                title: Text(option.label),
                trailing: option == settings.defaultFormat
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.of(context).pop(option),
              ),
          ],
        ),
      ),
    );
    if (format != null) {
      settings.defaultFormat = format;
    }
  }

  Future<void> _clearHistory(BuildContext context) async {
    final history = AppScope.of(context).history;
    final scope = history.capture();
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await confirmAction(
      context,
      title: 'Clear scan history?',
      message: 'All scans and searches will be removed from this device.',
      confirmLabel: 'Clear',
    );
    if (!confirmed || !context.mounted) return;
    final saved = await historyAction(
      context,
      () => history.clear(scope: scope),
    );
    if (!context.mounted || !saved) return;
    showAppSnackBar(messenger, 'Scan history cleared');
  }

  Future<void> _signOut(BuildContext context) async {
    final deps = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    deps.player.stop();

    final error = await deps.auth.signOut();
    if (!context.mounted) return;

    if (error != null) {
      showAppSnackBar(
        messenger,
        'Could not finish signing out. Please try again.',
      );
      return;
    }

    navigator.pop();
    showAppSnackBar(messenger, 'Signed out');
  }

  Future<void> _deleteAccount(BuildContext context) async {
    final deps = AppScope.of(context);
    final user = deps.auth.user;
    if (user == null) return;

    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final confirmed = await confirmAction(
      context,
      title: 'Delete your account?',
      message:
          'Your collections, wishlists and scan history will be permanently '
          'deleted from this device.',
      confirmLabel: 'Delete account',
    );

    if (!confirmed || !context.mounted) return;
    if (deps.auth.user?.id != user.id) return;

    final spotify = deps.streaming.spotify;
    await spotify.ready;
    if (!context.mounted || deps.auth.user?.id != user.id) return;
    if (spotify.busy) spotify.cancel();
    if (spotify.linked && !await spotify.unlink()) {
      if (context.mounted) {
        showAppSnackBar(
          messenger,
          'Could not remove the Spotify link. Try again.',
        );
      }
      return;
    }
    if (!context.mounted || deps.auth.user?.id != user.id) return;
    final error = await deps.auth.deleteAccount();

    if (error == null) {
      // SQLite cascades library/history deletion; clear mock caches.
      deps.library.forgetDeletedProfile(user.id);
      deps.history.forgetDeletedProfile(user.id);
      deps.player.stop();
    }

    if (!context.mounted) return;
    if (error != null) {
      showAppSnackBar(messenger, error.message);
      return;
    }

    navigator.pop();
    showAppSnackBar(messenger, 'Account deleted');
  }

  @override
  Widget build(BuildContext context) {
    final deps = AppScope.of(context);
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.white,
        scrolledUnderElevation: 0,
        title: const Text('Settings'),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([deps.auth, deps.settings]),
        builder: (context, _) {
          final user = deps.auth.user;
          return ListView(
            children: [
              const _Section('Account'),
              _Row(
                title: 'Display name',
                value: user?.displayName ?? '',
                onTap: () => _editDisplayName(context),
              ),
              _Row(
                title: 'Change password',
                chevron: true,
                onTap: () => showAppSnackBar(
                  ScaffoldMessenger.of(context),
                  "Password changes are not available for local accounts yet.",
                ),
              ),
              _Row(title: 'Email', value: user?.email ?? ''),
              if (user != null) const SpotifySettings(),
              const _Section('Preferences'),
              _Row(
                title: 'Default format',
                value: deps.settings.defaultFormat.label,
                onTap: () => _pickDefaultFormat(context),
              ),
              SwitchListTile(
                key: const Key('settings.autoplay'),
                title: const Text('Autoplay top track'),
                value: deps.settings.autoplayTopTrack,
                onChanged: (value) => deps.settings.autoplayTopTrack = value,
              ),
              const Divider(indent: AppSpacing.page, height: 1),
              _Row(
                title: 'Clear scan history',
                chevron: true,
                onTap: () => _clearHistory(context),
              ),
              const SizedBox(height: 24),
              _Row(
                title: 'Log out',
                chevron: true,
                onTap: () => _signOut(context),
              ),
              _Row(
                title: 'Delete account',
                chevron: true,
                onTap: () => _deleteAccount(context),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppSpacing.page, 24, 20, 4),
      child: SectionLabel(title),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.title,
    this.value,
    this.chevron = false,
    this.onTap,
  });

  final String title;
  final String? value;
  final bool chevron;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final value = this.value;
    final Widget? trailing;
    if (chevron) {
      trailing = const Icon(Icons.chevron_right);
    } else if (value != null) {
      trailing = Text(
        value,
        style: const TextStyle(fontSize: 16, color: AppColors.textSecondary),
      );
    } else {
      trailing = null;
    }
    return Column(
      children: [
        ListTile(
          title: Text(title, style: Theme.of(context).textTheme.titleMedium),
          trailing: trailing,
          onTap: onTap,
        ),
        const Divider(indent: AppSpacing.page, height: 1),
      ],
    );
  }
}

class _DisplayNameDialog extends StatefulWidget {
  const _DisplayNameDialog({required this.initial});

  final String initial;

  @override
  State<_DisplayNameDialog> createState() => _DisplayNameDialogState();
}

class _DisplayNameDialogState extends State<_DisplayNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final name = _controller.text.trim();
    if (name.isEmpty) return;
    Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Display name'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.words,
        decoration: AppInputs.outlined('Display name'),
        onSubmitted: (_) => _save(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}
