import 'package:flutter/material.dart';

import '../app_scope.dart';
import 'common.dart';

class SpotifySettings extends StatelessWidget {
  const SpotifySettings({super.key});

  @override
  Widget build(BuildContext context) {
    final account = AppScope.of(context).streaming.spotify;
    if (!account.configured) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) {
        final linked = account.linked;
        return ListTile(
          key: const Key('settings.spotify'),
          enabled: !account.busy || account.authorizing,
          title: Text(
            account.authorizing
                ? 'Cancel Spotify login'
                : linked
                ? 'Unlink Spotify'
                : 'Link Spotify',
          ),
          subtitle: Text(
            account.error ??
                (account.busy
                    ? 'Connecting…'
                    : linked
                    ? 'Linked to this profile on this device.'
                    : 'Use Spotify to find exact albums.'),
          ),
          trailing: Icon(
            account.authorizing
                ? Icons.close
                : linked
                ? Icons.link_off
                : Icons.link,
          ),
          onTap: () async {
            if (account.busy) {
              account.cancel();
              return;
            }
            if (linked) {
              if (await account.unlink() && context.mounted) {
                showAppSnackBar(
                  ScaffoldMessenger.of(context),
                  'Spotify unlinked',
                );
              }
            } else {
              await account.link();
              if (context.mounted && account.linked) {
                showAppSnackBar(
                  ScaffoldMessenger.of(context),
                  'Spotify linked',
                );
              }
            }
          },
        );
      },
    );
  }
}
