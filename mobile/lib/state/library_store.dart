import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/library_repository.dart';
import '../mock/mock_library.dart';
import '../models/album.dart';
import '../models/library.dart';
import 'auth_controller.dart';
import 'library_draft.dart';
import 'library_results.dart';
export 'library_results.dart';

class LibraryFailure implements Exception {
  const LibraryFailure(this.message);
  final String message;
}

/// A profile-scoped snapshot. Database writes finish before changes are shown.
///
/// Guests have no lists. Every account has exactly one wishlist: it is
/// created with the account's lists and cannot be deleted, and no second one
/// can be created (S3-01, PO decision 08/12/2026).
class LibraryStore extends ChangeNotifier {
  LibraryStore.mock(this._auth) : _repository = null {
    _auth.addListener(_onAuthChanged);
    _onAuthChanged();
  }
  LibraryStore.persistent(this._auth, LibraryRepository repository)
    : _repository = repository {
    _auth.addListener(_onAuthChanged);
    _onAuthChanged();
  }

  static const wishlistName = LibraryDraft.wishlistName;

  final AuthController _auth;
  final LibraryRepository? _repository;
  final Map<int, LibraryDraft> _mockProfiles = {};
  LibraryDraft _view = LibraryDraft([]);
  Future<void> _pending = Future.value();
  int? _profileId;
  int _generation = 0;
  bool _disposed = false;
  bool isLoading = false;
  String? error;
  Future<void> get settled => _pending;
  List<AlbumList> get lists => _view.lists;
  List<AlbumList> listsOf(ListKind kind) => _view.listsOf(kind);

  /// The user's one wishlist; null for guests and while loading.
  AlbumList? get wishlist => _view.wishlist;
  AlbumList? listById(String id) => _view.listById(id);
  int get ownedCount => _view.ownedCount;
  int get wishlistCount => _view.wishlistCount;
  List<AlbumList> listsContaining(String albumId) =>
      _view.listsContaining(albumId);
  bool nameExists(String name, {String? exceptListId}) =>
      _view.nameExists(name, exceptListId: exceptListId);
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool _current(int generation, int? id) =>
      !_disposed && generation == _generation && id == _auth.user?.id;
  Future<T> _queue<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  void _onAuthChanged() {
    final id = _auth.user?.id;
    if (id == _profileId) return;
    _profileId = id;
    _generation++;
    _view = LibraryDraft([]);
    error = null;
    isLoading = false;
    if (_repository == null && id != null) {
      _view = _mockProfiles.putIfAbsent(id, () {
        var next = 0;
        return LibraryDraft(
          _auth.user?.email == AuthController.demoEmail
              ? MockLibrary.demoLists(nextId: () => 'demo-${next++}')
              : [],
        )..ensureOneWishlist();
      });
    }
    _notify();
    if (_repository != null && id != null) unawaited(reload());
  }

  Future<void> reload() async {
    final id = _profileId;
    final repository = _repository;
    if (repository == null || id == null || _disposed) return;
    final generation = _generation;
    isLoading = true;
    error = null;
    _notify();
    await _queue(() async {
      if (!_current(generation, id)) return;
      try {
        var loaded = await repository.load(id);
        if (loaded.where((l) => l.kind == ListKind.wishlist).length != 1) {
          await repository.mutate(
            id,
            (draft) => draft.ensureOneWishlist(),
            isCurrent: () => _current(generation, id),
          );
          loaded = await repository.load(id);
        }
        if (_current(generation, id)) _view = LibraryDraft(loaded);
      } catch (_) {
        if (_current(generation, id)) {
          error = 'Could not load your library. Please try again.';
        }
      } finally {
        if (_current(generation, id)) {
          isLoading = false;
          _notify();
        }
      }
    });
  }

  Future<T> _write<T>(T Function(LibraryDraft) edit) async {
    final id = _profileId;
    final generation = _generation;
    if (id == null || _disposed) {
      throw const LibraryFailure('Sign in before saving to your library.');
    }
    return _queue(() async {
      if (!_current(generation, id)) {
        throw const LibraryFailure('Your account changed. Please try again.');
      }
      try {
        final repository = _repository;
        final T result;
        if (repository == null) {
          result = edit(_view);
        } else {
          result = await repository.mutate(
            id,
            edit,
            isCurrent: () => _current(generation, id),
          );
          final loaded = await repository.load(id);
          if (_current(generation, id)) _view = LibraryDraft(loaded);
        }
        if (!_current(generation, id)) {
          throw const LibraryFailure(
            'Your account changed. Please reopen your library.',
          );
        }
        error = null;
        _notify();
        return result;
      } on LibraryFailure {
        rethrow;
      } catch (_) {
        throw const LibraryFailure(
          'Could not update your library. Reopen it and try again.',
        );
      }
    });
  }

  void _validName(LibraryDraft draft, String name, {String? except}) {
    if (name.trim().isEmpty || name.trim().length > 100) {
      throw const LibraryFailure('Use a list name of 1 to 100 characters.');
    }
    if (draft.nameExists(name, exceptListId: except)) {
      throw const LibraryFailure('A list with this name already exists.');
    }
  }

  void _requireList(LibraryDraft draft, String id) {
    if (draft.listById(id) == null) {
      throw const LibraryFailure('This list is no longer available.');
    }
  }

  void _requireEntry(LibraryDraft draft, String listId, String entryId) {
    _requireList(draft, listId);
    if (!draft.listById(listId)!.entries.any((e) => e.id == entryId)) {
      throw const LibraryFailure('This entry is no longer available.');
    }
  }

  Future<String> createList(String name, ListKind kind) => _write((draft) {
    final existing = kind == ListKind.wishlist ? draft.wishlist : null;
    if (existing != null) return existing.id;
    _validName(draft, name);
    return draft.createList(name, kind);
  });
  Future<bool> renameList(String id, String name) => _write((draft) {
    _requireList(draft, id);
    _validName(draft, name, except: id);
    draft.renameList(id, name);
    return true;
  });
  Future<bool> deleteList(String id) => _write((draft) {
    _requireList(draft, id);
    if (draft.listById(id)!.kind == ListKind.wishlist) {
      throw const LibraryFailure('The wishlist cannot be deleted.');
    }
    draft.deleteList(id);
    return true;
  });
  Future<AddAlbumResult> addAlbum({
    required String listId,
    required Album album,
    MediaFormat? format,
    bool ghost = false,
  }) => _write(
    (draft) => draft.addAlbum(
      listId: listId,
      album: album,
      format: format,
      ghost: ghost,
    ),
  );
  Future<TransferResult> addAlbums({
    required String listId,
    required List<Album> albums,
    required MediaFormat format,
  }) => _write(
    (draft) => draft.addAlbums(listId: listId, albums: albums, format: format),
  );
  Future<bool> updateEntry(
    String listId,
    String entryId, {
    MediaFormat? format,
    String? condition,
    String? notes,
    String? lookingFor,
  }) => _write((draft) {
    _requireEntry(draft, listId, entryId);
    draft.updateEntry(
      listId,
      entryId,
      format: format,
      condition: condition,
      notes: notes,
      lookingFor: lookingFor,
    );
    return true;
  });
  Future<bool> markOwned(String listId, String entryId, MediaFormat format) =>
      _write((draft) {
        _requireEntry(draft, listId, entryId);
        draft.markOwned(listId, entryId, format);
        return true;
      });
  Future<bool> removeEntries(String listId, Set<String> ids) => _write((draft) {
    _requireList(draft, listId);
    draft.removeEntries(listId, ids);
    return true;
  });
  Future<TransferResult> copyEntries(String from, String to, Set<String> ids) =>
      _write((draft) {
        _requireList(draft, from);
        _requireList(draft, to);
        return draft.copyEntries(from, to, ids);
      });
  Future<TransferResult> moveEntries(String from, String to, Set<String> ids) =>
      _write((draft) {
        _requireList(draft, from);
        _requireList(draft, to);
        return draft.moveEntries(from, to, ids);
      });

  /// SQLite account deletion already cascades to lists and entries.
  void forgetDeletedProfile(int id) {
    _mockProfiles.remove(id);
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _auth.removeListener(_onAuthChanged);
    super.dispose();
  }
}
