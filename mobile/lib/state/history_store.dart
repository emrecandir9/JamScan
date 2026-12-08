import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/history_repository.dart';
import '../mock/mock_library.dart';
import '../models/album.dart';
import '../models/history.dart';
import 'auth_controller.dart';

/// Capture before asynchronous recognition/search or a delete confirmation.
/// A guest scope stays a guest scope, even if the user later signs in.
class HistoryScope {
  HistoryScope._(this._store, this.userId, this._generation);
  final HistoryStore _store;
  final int? userId;
  final int _generation;
}

class HistoryFailure implements Exception {
  const HistoryFailure(this.message);
  final String message;
}

class HistoryStore extends ChangeNotifier {
  HistoryStore.mock(this._auth) : _repository = null {
    _auth.addListener(_onAuthChanged);
    _onAuthChanged();
  }
  HistoryStore.persistent(this._auth, HistoryRepository repository)
    : _repository = repository {
    _auth.addListener(_onAuthChanged);
    _onAuthChanged();
  }
  final AuthController _auth;
  final HistoryRepository? _repository;
  final Map<int, List<HistoryItem>> _mockProfiles = {};
  final Expando<HistoryScope> _eventScopes = Expando();
  final Expando<bool> _recordedEvents = Expando();
  List<HistoryItem> _items = [];
  Future<void> _pending = Future.value();
  int? _profileId;
  int _generation = 0;
  int _nextId = 0;
  bool _disposed = false;
  bool isLoading = false;
  String? error;
  Future<void> get settled => _pending;
  List<HistoryItem> get items => List.unmodifiable(_items);
  int get scanCount =>
      _items.where((item) => item.kind == HistoryKind.scan).length;

  HistoryScope capture() => HistoryScope._(this, _profileId, _generation);
  HistoryScope scopeFor(Object event) => _eventScopes[event] ??= capture();
  bool isCurrent(HistoryScope scope) =>
      !_disposed &&
      identical(scope._store, this) &&
      scope._generation == _generation &&
      scope.userId == _auth.user?.id;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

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
    _items = [];
    error = null;
    isLoading = false;
    if (_repository == null && id != null) {
      _items = _mockProfiles.putIfAbsent(
        id,
        () => _auth.user?.email == AuthController.demoEmail
            ? MockLibrary.demoHistory(
                DateTime.now(),
                nextId: () => 'mock-${_nextId++}',
              )
            : [],
      );
    }
    _notify();
    if (_repository != null && id != null) unawaited(reload());
  }

  Future<void> reload() async {
    final repository = _repository;
    final scope = capture();
    if (repository == null || scope.userId == null || _disposed) return;
    isLoading = true;
    error = null;
    _notify();
    await _queue(() async {
      if (!isCurrent(scope)) return;
      try {
        final loaded = await repository.load(scope.userId);
        if (isCurrent(scope)) _items = loaded;
      } catch (_) {
        if (isCurrent(scope)) {
          error = 'Could not load your history. Please try again.';
        }
      } finally {
        if (isCurrent(scope)) {
          isLoading = false;
          _notify();
        }
      }
    });
  }

  Future<bool> _write(
    HistoryScope scope,
    Future<bool> Function() action,
  ) async {
    if (scope.userId == null || !isCurrent(scope)) return false;
    return _queue(() async {
      if (!isCurrent(scope)) return false;
      try {
        final changed = await action();
        if (!isCurrent(scope)) return false;
        final repository = _repository;
        if (repository != null) {
          final loaded = await repository.load(scope.userId);
          if (!isCurrent(scope)) return false;
          _items = loaded;
        }
        error = null;
        _notify();
        return changed;
      } on HistoryCancelled {
        return false;
      } catch (_) {
        if (!isCurrent(scope)) return false;
        throw const HistoryFailure(
          'Could not update your history. Please reopen it and try again.',
        );
      }
    });
  }

  Future<bool> recordScan(Album album, {HistoryScope? scope, Object? event}) =>
      _record(HistoryKind.scan, album, scope: scope, event: event);
  Future<bool> recordSearch(
    String query,
    Album album, {
    bool afterFailedScan = false,
    HistoryScope? scope,
    Object? event,
  }) => _record(
    HistoryKind.search,
    album,
    query: query,
    afterFailedScan: afterFailedScan,
    scope: scope,
    event: event,
  );

  Future<bool> _record(
    HistoryKind kind,
    Album album, {
    String? query,
    bool afterFailedScan = false,
    HistoryScope? scope,
    Object? event,
  }) {
    final owner = scope ?? (event == null ? capture() : scopeFor(event));
    final createdAt = DateTime.now();
    return _write(owner, () async {
      if (event != null && _recordedEvents[event] == true) return false;
      final repository = _repository;
      if (repository == null) {
        _items.insert(
          0,
          HistoryItem(
            id: 'mock-${_nextId++}',
            kind: kind,
            album: album,
            query: query?.trim(),
            afterFailedScan: afterFailedScan,
            createdAt: createdAt,
          ),
        );
      } else {
        await repository.record(
          userId: owner.userId,
          kind: kind,
          album: album,
          query: query,
          afterFailedScan: afterFailedScan,
          createdAt: createdAt,
          isCurrent: () => isCurrent(owner),
        );
      }
      if (event != null) _recordedEvents[event] = true;
      return true;
    });
  }

  Future<bool> remove(String id, {HistoryScope? scope}) {
    final owner = scope ?? capture();
    return _write(owner, () async {
      final repository = _repository;
      if (repository == null) {
        final count = _items.length;
        _items.removeWhere((item) => item.id == id);
        return count != _items.length;
      }
      final entryId = int.tryParse(id);
      if (entryId == null) return false;
      return await repository.remove(
            userId: owner.userId,
            entryId: entryId,
            isCurrent: () => isCurrent(owner),
          ) >
          0;
    });
  }

  Future<bool> clear({HistoryScope? scope}) {
    final owner = scope ?? capture();
    return _write(owner, () async {
      final repository = _repository;
      if (repository == null) {
        _items.clear();
      } else {
        await repository.clear(
          userId: owner.userId,
          isCurrent: () => isCurrent(owner),
        );
      }
      return true;
    });
  }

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
