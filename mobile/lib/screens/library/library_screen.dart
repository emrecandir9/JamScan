import 'library_feedback.dart';

import 'package:flutter/material.dart';

import '../../app_scope.dart';
import '../../models/library.dart';
import '../../routing/app_navigation.dart';
import '../../state/auth_controller.dart';
import '../../state/shell_controller.dart';
import '../../theme/app_theme.dart';
import '../../widgets/album_art.dart';
import '../../widgets/common.dart';
import '../../widgets/taskbars.dart';
import 'list_dialogs.dart';
import '../video_import/start_video_import.dart';

/// Library tab: the wishlist and the collections in one grid, wishlist
/// first (S3-01; 15a lists, 15b empty, 15c guest).
class LibraryScreen extends StatefulWidget {
  const LibraryScreen({super.key});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _filter = TextEditingController();
  bool _searching = false;
  AuthController? _auth;
  int? _userId;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final auth = AppScope.of(context).auth;
    if (!identical(auth, _auth)) {
      _auth?.removeListener(_onAuthChanged);
      _auth = auth..addListener(_onAuthChanged);
      _userId = auth.user?.id;
    }
  }

  @override
  void dispose() {
    _auth?.removeListener(_onAuthChanged);
    _filter.dispose();
    super.dispose();
  }

  /// The tab stays alive in the shell, so a search typed by one account
  /// would otherwise still filter the next account's lists. Start fresh
  /// whenever a different user (or a guest) takes over (S3-02).
  void _onAuthChanged() {
    final id = _auth?.user?.id;
    if (id == _userId) return;
    _userId = id;
    setState(() {
      _searching = false;
      _filter.clear();
    });
  }

  /// Only collections can be created; the one wishlist always exists.
  Future<void> _createList() => showListNameDialog(context);

  void _toggleSearch() {
    setState(() {
      _searching = !_searching;
      if (!_searching) {
        _filter.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final deps = AppScope.of(context);
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ListenableBuilder(
          listenable: Listenable.merge([deps.auth, deps.library]),
          builder: (context, _) {
            if (!deps.auth.isSignedIn) {
              return const _GuestLibrary();
            }
            if (deps.library.isLoading || deps.library.error != null) {
              return LibraryStatus(library: deps.library);
            }
            return Column(
              children: [
                _Header(
                  onSearch: _toggleSearch,
                  onCreate: _createList,
                  searching: _searching,
                ),
                if (_searching)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: TextField(
                      key: const Key('library.filter'),
                      controller: _filter,
                      autofocus: true,
                      onChanged: (_) => setState(() {}),
                      decoration: AppInputs.search('Search your lists'),
                    ),
                  ),
                Expanded(child: _ListGrid(filter: _filter.text)),
              ],
            );
          },
        ),
      ),
      bottomNavigationBar: const MainTaskbar(current: AppTab.library),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.onSearch,
    required this.onCreate,
    required this.searching,
  });

  final VoidCallback onSearch;
  final VoidCallback onCreate;
  final bool searching;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'Library',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
          ),
          IconButton(
            tooltip: searching ? 'Close search' : 'Search library',
            icon: Icon(searching ? Icons.close : Icons.search),
            onPressed: onSearch,
          ),
          IconButton(
            tooltip: 'New collection',
            icon: const Icon(Icons.add),
            onPressed: onCreate,
          ),
        ],
      ),
    );
  }
}

class _GuestLibrary extends StatelessWidget {
  const _GuestLibrary();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
          child: SizedBox(
            height: 48,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Library',
                style: Theme.of(context).textTheme.headlineMedium,
              ),
            ),
          ),
        ),
        Expanded(
          child: EmptyState(
            icon: Icons.person_outline,
            title: 'Sign in to build your library',
            message:
                'Save albums you own, keep a wishlist and revisit your scan '
                'history.',
            actions: [
              FilledButton(
                onPressed: () => AppNav.signIn(context),
                child: const Text('Sign in'),
              ),
              OutlinedButton(
                onPressed: () => AppNav.signIn(context, register: true),
                child: const Text('Create account'),
              ),
              TextButton(
                onPressed: () => AppNav.switchTab(context, AppTab.scan),
                child: const Text('Keep scanning as guest'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ListGrid extends StatelessWidget {
  const _ListGrid({required this.filter});

  final String filter;

  bool _matches(AlbumList list, String query) {
    if (query.isEmpty) {
      return true;
    }
    if (list.name.toLowerCase().contains(query)) {
      return true;
    }
    return list.entries.any(
      (entry) =>
          entry.album.title.toLowerCase().contains(query) ||
          entry.album.artist.toLowerCase().contains(query),
    );
  }

  Future<void> _showListOptions(BuildContext context, AlbumList list) async {
    final library = AppScope.of(context).library;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Rename list'),
              onTap: () => Navigator.of(context).pop('rename'),
            ),
            // The one wishlist cannot be deleted (S3-01).
            if (list.kind != ListKind.wishlist)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete list'),
                onTap: () => Navigator.of(context).pop('delete'),
              ),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    if (action == 'rename') {
      await showListNameDialog(context, rename: list);
    } else if (action == 'delete') {
      if (await confirmDeleteList(context, list)) {
        if (!context.mounted) return;
        await libraryAction(context, () => library.deleteList(list.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final library = AppScope.of(context).library;
    final wishlist = library.wishlist;
    final collections = library.listsOf(ListKind.collection);
    // The wishlist comes first, then the collections (S3-01).
    final all = [?wishlist, ...collections];
    final query = filter.trim().toLowerCase();
    final lists = all.where((list) => _matches(list, query)).toList();

    final empty =
        collections.isEmpty && (wishlist == null || wishlist.entries.isEmpty);
    if (empty) {
      return EmptyState(
        icon: Icons.view_week_outlined,
        title: 'Your library is empty',
        message: 'Scan an album cover and save it to start your collection.',
        actions: [
          FilledButton.icon(
            onPressed: () => AppNav.switchTab(context, AppTab.scan),
            icon: const Icon(Icons.photo_camera_outlined),
            label: const Text('Scan an album'),
          ),
          OutlinedButton.icon(
            onPressed: () => startVideoImport(context),
            icon: const Icon(Icons.video_library_outlined),
            label: const Text('Import a shelf video'),
          ),
        ],
      );
    }

    if (lists.isEmpty) {
      return const EmptyState(
        icon: Icons.search,
        title: 'No lists match',
        message: 'Try a list name, an album title or an artist.',
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 20,
        crossAxisSpacing: 16,
        childAspectRatio: 0.7,
      ),
      itemCount: lists.length,
      itemBuilder: (context, index) {
        final list = lists[index];
        return _ListCard(
          list: list,
          onTap: () => AppNav.openList(context, list.id),
          onLongPress: () => _showListOptions(context, list),
        );
      },
    );
  }
}

class _ListCard extends StatelessWidget {
  const _ListCard({
    required this.list,
    required this.onTap,
    required this.onLongPress,
  });

  final AlbumList list;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final covers = list.entries.take(4).toList();
    final isWishlist = list.kind == ListKind.wishlist;

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: covers.isEmpty
                ? _EmptyListTile(
                    icon: isWishlist
                        ? Icons.favorite_border
                        : Icons.library_music_outlined,
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final tile = (constraints.maxWidth - 2) / 2;
                      return Wrap(
                        spacing: 2,
                        runSpacing: 2,
                        children: [
                          for (var i = 0; i < 4; i++)
                            if (i < covers.length)
                              AlbumArt(
                                album: covers[i].album,
                                ghost: covers[i].isGhost,
                                size: tile,
                                radius: 0,
                              )
                            else
                              Container(
                                width: tile,
                                height: tile,
                                color: AppColors.surfaceMuted,
                              ),
                        ],
                      );
                    },
                  ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              if (isWishlist) ...[
                const Icon(Icons.favorite, size: 16),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  list.name,
                  key: Key('listCard.name.${list.id}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ],
          ),
          Text(
            list.countLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}

/// One "Empty" tile for a list without albums, in place of four grey
/// squares that looked like missing images (S3-01).
class _EmptyListTile extends StatelessWidget {
  const _EmptyListTile({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('listCard.empty'),
      decoration: BoxDecoration(
        color: AppColors.surfaceMuted,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 40, color: AppColors.textMuted),
          const SizedBox(height: 8),
          Text('Empty', style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }
}
