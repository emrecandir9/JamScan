import '../models/album.dart';
import '../models/library.dart';
import 'library_results.dart';

/// Private working copy: changes are published only after SQLite commits.
class LibraryDraft {
  LibraryDraft(List<AlbumList> lists) : _lists = List.of(lists);

  static const wishlistName = 'Wishlist';

  final List<AlbumList> _lists;
  int _nextId = 0;
  String _id() => 'new-${_nextId++}';

  /// All lists of the current user, collections first.
  List<AlbumList> get lists => List.unmodifiable(_lists);

  List<AlbumList> listsOf(ListKind kind) {
    return _lists.where((list) => list.kind == kind).toList();
  }

  /// The account's one wishlist; null for guests.
  AlbumList? get wishlist {
    for (final list in _lists) {
      if (list.kind == ListKind.wishlist) {
        return list;
      }
    }
    return null;
  }

  /// Every account has exactly one wishlist (S3-01). Creates it when it is
  /// missing. Accounts saved before this rule may have several: their albums
  /// and notes move into the first one. Returns whether anything changed.
  bool ensureOneWishlist() {
    final wishlists = listsOf(ListKind.wishlist);
    if (wishlists.length == 1) {
      return false;
    }
    if (wishlists.isEmpty) {
      createList(wishlistName, ListKind.wishlist);
      return true;
    }
    final keepId = wishlists.first.id;
    for (final extra in wishlists.skip(1)) {
      for (final entry in extra.entries) {
        _keepNotes(keepId, entry);
      }
      copyEntries(extra.id, keepId, {for (final e in extra.entries) e.id});
      _lists.removeWhere((list) => list.id == extra.id);
    }
    return true;
  }

  /// Adds the notes of [duplicate] to the same album's entry in [listId].
  void _keepNotes(String listId, ListEntry duplicate) {
    for (final kept in listById(listId)!.entries) {
      if (kept.album.id == duplicate.album.id &&
          duplicate.notes.isNotEmpty &&
          duplicate.notes != kept.notes) {
        final notes = kept.notes.isEmpty
            ? duplicate.notes
            : '${kept.notes}\n${duplicate.notes}';
        updateEntry(listId, kept.id, notes: notes);
      }
    }
  }

  AlbumList? listById(String id) {
    for (final list in _lists) {
      if (list.id == id) {
        return list;
      }
    }
    return null;
  }

  /// Albums owned across all collections (ghosts excluded).
  int get ownedCount =>
      listsOf(ListKind.collection)
          .fold(0, (sum, list) => sum + list.ownedCount);

  /// Albums in the wishlist.
  int get wishlistCount =>
      listsOf(ListKind.wishlist)
          .fold(0, (sum, list) => sum + list.entries.length);

  /// Lists that already contain [albumId].
  List<AlbumList> listsContaining(String albumId) {
    return _lists.where((list) => list.containsAlbum(albumId)).toList();
  }

  bool nameExists(String name, {String? exceptListId}) {
    final wanted = name.trim().toLowerCase();
    return _lists.any(
      (list) =>
          list.id != exceptListId && list.name.trim().toLowerCase() == wanted,
    );
  }

  /// Creates a collection and returns its id.
  ///
  /// There is only one wishlist: asking for a wishlist returns the id of the
  /// existing one and creates nothing.
  String createList(String name, ListKind kind) {
    final existing = kind == ListKind.wishlist ? wishlist : null;
    if (existing != null) {
      return existing.id;
    }
    final list = AlbumList(id: _id(), name: name.trim(), kind: kind);
    _lists.add(list);
    return list.id;
  }

  void renameList(String listId, String name) {
    _replace(listId, (list) => list.copyWith(name: name.trim()));
  }

  void deleteList(String listId) {
    _lists.removeWhere((list) => list.id == listId);
  }

  AddAlbumResult addAlbum({
    required String listId,
    required Album album,
    MediaFormat? format,
    bool ghost = false,
  }) {
    final list = listById(listId);
    if (list == null) {
      return AddAlbumResult.listMissing;
    }
    if (list.containsAlbum(album.id)) {
      return AddAlbumResult.duplicate;
    }
    final entry = ListEntry(
      id: _id(),
      album: album,
      addedAt: DateTime.now(),
      format: ghost ? null : format,
      isGhost: ghost,
    );
    _replace(
      listId,
      (list) => list.copyWith(entries: [entry, ...list.entries]),
    );
    return AddAlbumResult.added;
  }

  /// Adds [albums] to a list as owned copies in [format], with one update.
  /// A wanted (ghost) entry for one of them becomes an owned copy and counts
  /// as added. Albums already owned in the list, or repeated in [albums],
  /// are skipped.
  TransferResult addAlbums({
    required String listId,
    required List<Album> albums,
    required MediaFormat format,
  }) {
    final list = listById(listId);
    if (list == null) {
      return const TransferResult(transferred: 0, skipped: 0);
    }
    final ghosts = {
      for (final entry in list.entries)
        if (entry.isGhost) entry.album.id,
    };
    final seen = {for (final entry in list.entries) entry.album.id};
    final owned = <String>{};
    final added = <ListEntry>[];
    for (final album in albums) {
      if (ghosts.remove(album.id)) {
        owned.add(album.id);
        continue;
      }
      if (!seen.add(album.id)) continue;
      added.add(
        ListEntry(
          id: _id(),
          album: album,
          addedAt: DateTime.now(),
          format: format,
        ),
      );
    }
    _replace(
      listId,
      (list) => list.copyWith(
        entries: [
          ...added.reversed,
          for (final entry in list.entries)
            owned.contains(entry.album.id)
                ? entry.copyWith(isGhost: false, format: format)
                : entry,
        ],
      ),
    );
    final transferred = added.length + owned.length;
    return TransferResult(
      transferred: transferred,
      skipped: albums.length - transferred,
    );
  }

  void updateEntry(
    String listId,
    String entryId, {
    MediaFormat? format,
    String? condition,
    String? notes,
    String? lookingFor,
  }) {
    _updateEntry(
      listId,
      entryId,
      (entry) => entry.copyWith(
        format: format,
        condition: condition,
        notes: notes,
        lookingFor: lookingFor,
      ),
    );
  }

  /// Turns a ghost into an owned copy.
  void markOwned(String listId, String entryId, MediaFormat format) {
    _updateEntry(
      listId,
      entryId,
      (entry) => entry.copyWith(isGhost: false, format: format),
    );
  }

  void removeEntries(String listId, Set<String> entryIds) {
    _replace(
      listId,
      (list) => list.copyWith(
        entries: list.entries
            .where((entry) => !entryIds.contains(entry.id))
            .toList(),
      ),
    );
  }

  /// Copies entries into another list. Albums already there are skipped.
  TransferResult copyEntries(
    String fromListId,
    String toListId,
    Set<String> entryIds,
  ) {
    final from = listById(fromListId);
    final to = listById(toListId);
    if (from == null || to == null) {
      return const TransferResult(transferred: 0, skipped: 0);
    }

    final copies = <ListEntry>[];
    var skipped = 0;
    for (final entry in from.entries) {
      if (!entryIds.contains(entry.id)) {
        continue;
      }
      if (to.containsAlbum(entry.album.id)) {
        skipped++;
        continue;
      }
      // Wishlists hold albums the user wants; ghosts become plain entries.
      final copy = entry.copyWith(id: _id());
      copies.add(
        to.kind == ListKind.wishlist && copy.isGhost
            ? copy.copyWith(isGhost: false)
            : copy,
      );
    }
    _replace(
      toListId,
      (list) => list.copyWith(entries: [...copies, ...list.entries]),
    );
    return TransferResult(transferred: copies.length, skipped: skipped);
  }

  /// Moves entries into another list. Albums already there stay where they
  /// are and are reported as skipped.
  TransferResult moveEntries(
    String fromListId,
    String toListId,
    Set<String> entryIds,
  ) {
    final to = listById(toListId);
    final from = listById(fromListId);
    if (from == null || to == null) {
      return const TransferResult(transferred: 0, skipped: 0);
    }
    final movable = from.entries
        .where(
          (entry) =>
              entryIds.contains(entry.id) && !to.containsAlbum(entry.album.id),
        )
        .map((entry) => entry.id)
        .toSet();
    final result = copyEntries(fromListId, toListId, movable);
    removeEntries(fromListId, movable);
    return TransferResult(
      transferred: result.transferred,
      skipped: entryIds.length - movable.length,
    );
  }

  void _updateEntry(
    String listId,
    String entryId,
    ListEntry Function(ListEntry entry) update,
  ) {
    _replace(
      listId,
      (list) => list.copyWith(
        entries: [
          for (final entry in list.entries)
            entry.id == entryId ? update(entry) : entry,
        ],
      ),
    );
  }

  void _replace(String listId, AlbumList Function(AlbumList list) update) {
    final lists = _lists;
    final index = lists.indexWhere((list) => list.id == listId);
    if (index < 0) {
      return;
    }
    lists[index] = update(lists[index]);
  }
}
