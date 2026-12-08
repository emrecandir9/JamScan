import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/history_repository.dart';
import 'package:jamscan/data/library_repository.dart';
import 'package:jamscan/data/local/app_database.dart' show AppDatabase;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/history.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/password_hasher.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/history_store.dart';
import 'package:jamscan/state/library_store.dart';

class _Passwords implements PasswordHasher {
  @override
  Future<String> hash(String value) async => 'test-only:$value';
  @override
  Future<bool> verify(String value, String encoded) async =>
      encoded == 'test-only:$value';
}

class _Repository extends HistoryRepository {
  _Repository(super.db);
  bool failLoad = false;
  Completer<void>? gate;
  Completer<void>? entered;
  @override
  Future<List<HistoryItem>> load(int? userId) async {
    final pending = gate;
    if (pending != null) {
      gate = null;
      entered?.complete();
      await pending.future;
    }
    if (failLoad) throw StateError('Test read failure');
    return super.load(userId);
  }
}

void main() {
  late Directory directory;
  late File file;
  late AppDatabase db;
  late AuthController auth;
  late _Repository repository;
  late HistoryStore history;
  void open() {
    db = AppDatabase.withExecutor(NativeDatabase(file));
    auth = AuthController.persistent(
      LocalAuthService(users: db.userDao, passwords: _Passwords()),
    );
    repository = _Repository(db);
    history = HistoryStore.persistent(auth, repository);
  }

  Future<void> close() async {
    history.dispose();
    await history.settled;
    auth.dispose();
    await db.close();
  }

  Future<void> register(String name) async {
    expect(
      await auth.register(
        displayName: name,
        email: '$name@example.com',
        password: 'password123',
      ),
      isNull,
    );
    await history.settled;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jamscan-history-');
    file = File('${directory.path}/history.sqlite');
    open();
    await register('alice');
  });
  tearDown(() async {
    await close();
    await directory.delete(recursive: true);
  });

  test(
    'scan, search query, failure flag and album tracks survive restart',
    () async {
      await history.recordScan(MockCatalog.rumours);
      await history.recordSearch(
        ' blue train ',
        MockCatalog.blueTrain,
        afterFailedScan: true,
      );
      final ids = history.items.map((row) => row.id).toList();
      final dates = history.items.map((row) => row.createdAt).toList();
      await close();
      open();
      await auth.signIn(email: 'alice@example.com', password: 'password123');
      await history.settled;
      expect(history.items.map((row) => row.id), ids);
      expect(history.items.map((row) => row.createdAt), dates);
      expect(history.items.first.query, 'blue train');
      expect(history.items.first.kind, HistoryKind.search);
      expect(history.items.first.afterFailedScan, isTrue);
      expect(
        history.items.first.album!.tracks.length,
        MockCatalog.blueTrain.tracks.length,
      );
      expect(history.scanCount, 1);
    },
  );

  test('logout clears immediately and profiles cannot see or delete each others rows', () async {
    await history.recordScan(MockCatalog.rumours);
    final alice = auth.user!.id;
    final id = history.items.single.id;
    final signOut = auth.signOut();
    expect(history.items, isEmpty);
    await signOut;
    await register('bob');
    expect(history.items, isEmpty);
    expect(await history.remove(id), isFalse);
    await history.recordSearch('Blue', MockCatalog.blueTrain);
    await history.clear();
    expect(await repository.load(alice), hasLength(1));
    await auth.signOut();
    await auth.signIn(email: 'alice@example.com', password: 'password123');
    await history.settled;
    expect(history.items.single.id, id);
  });

  test('guest recording creates neither history nor album rows', () async {
    await auth.signOut();
    final scope = history.capture();
    expect(await history.recordScan(MockCatalog.rumours), isFalse);
    expect(await history.recordSearch('Blue', MockCatalog.blueTrain), isFalse);
    expect(
      await repository.record(
        userId: null,
        kind: HistoryKind.scan,
        album: MockCatalog.rumours,
        createdAt: DateTime.now(),
        isCurrent: () => true,
      ),
      isNull,
    );
    await register('bob');
    expect(
      await history.recordScan(MockCatalog.rumours, scope: scope),
      isFalse,
    );
    expect(await db.select(db.historyEntries).get(), isEmpty);
    expect(await db.select(db.albums).get(), isEmpty);
  });

  test('old scan/search scope stays invalid even after signing back into the same profile', () async {
    final old = history.capture();
    await auth.signOut();
    await auth.signIn(email: 'alice@example.com', password: 'password123');
    await history.settled;
    expect(
      await history.recordSearch('Old', MockCatalog.rumours, scope: old),
      isFalse,
    );
    expect(history.items, isEmpty);
    await history.recordScan(MockCatalog.rumours);
    expect(history.items, hasLength(1));
  });

  test('same live event is recorded once but a new scan of the same album is retained', () async {
    final event = Object();
    history.scopeFor(event);
    final results = await Future.wait([
      history.recordScan(MockCatalog.rumours, event: event),
      history.recordScan(MockCatalog.rumours, event: event),
    ]);
    expect(results, [true, false]);
    await history.recordScan(MockCatalog.rumours, event: Object());
    expect(history.items, hasLength(2));
    expect(await db.select(db.albums).get(), hasLength(1));
    await auth.signOut();
    await register('bob');
    expect(
      await history.recordScan(MockCatalog.rumours, event: event),
      isFalse,
    );
  });

  test('late load is discarded after profile switching', () async {
    await history.recordScan(MockCatalog.rumours);
    final gate = Completer<void>();
    repository.gate = gate;
    repository.entered = Completer<void>();
    final load = history.reload();
    await repository.entered!.future;
    await auth.signOut();
    expect(history.items, isEmpty);
    gate.complete();
    await load;
    expect(history.items, isEmpty);
    expect(history.isLoading, isFalse);
  });

  test(
    'queued record and stale clear confirmation cannot affect the next profile',
    () async {
      final scope = history.capture();
      final gate = Completer<void>();
      repository.gate = gate;
      repository.entered = Completer<void>();
      final loading = history.reload();
      await repository.entered!.future;
      final record = history.recordScan(MockCatalog.rumours);
      await auth.signOut();
      gate.complete();
      await loading;
      expect(await record, isFalse);
      await register('bob');
      await history.recordScan(MockCatalog.blueTrain);
      expect(await history.clear(scope: scope), isFalse);
      expect(history.items.single.album!.id, MockCatalog.blueTrain.id);
    },
  );

  test('remove and clear persist without deleting saved collections or cached albums', () async {
    final library = LibraryStore.persistent(auth, LibraryRepository(db));
    await library.settled;
    final list = await library.createList('Shelf', ListKind.collection);
    await library.addAlbum(listId: list, album: MockCatalog.rumours);
    await history.recordScan(MockCatalog.rumours);
    await history.recordSearch('Blue', MockCatalog.blueTrain);
    expect(await history.remove(history.items.first.id), isTrue);
    await history.reload();
    expect(history.items, hasLength(1));
    await history.clear();
    library.dispose();
    await library.settled;
    await close();
    open();
    await auth.signIn(email: 'alice@example.com', password: 'password123');
    await history.settled;
    expect(history.items, isEmpty);
    expect(await db.select(db.listEntries).get(), hasLength(1));
    expect(await db.select(db.albums).get(), hasLength(2));
  });

  test(
    'failed insert rolls back album cache and does not poison later writes',
    () async {
      await db.customStatement(
        "CREATE TRIGGER reject_history BEFORE INSERT ON history_entries BEGIN SELECT RAISE(ABORT, 'test failure'); END",
      );
      final event = Object();
      await expectLater(
        history.recordScan(MockCatalog.rumours, event: event),
        throwsA(isA<HistoryFailure>()),
      );
      expect(history.items, isEmpty);
      expect(await db.select(db.albums).get(), isEmpty);
      await db.customStatement('DROP TRIGGER reject_history');
      await history.recordScan(MockCatalog.rumours, event: event);
      expect(history.items, hasLength(1));
    },
  );

  test('failed deletion keeps displayed history and supports retry', () async {
    await history.recordScan(MockCatalog.rumours);
    await db.customStatement(
      "CREATE TRIGGER reject_delete BEFORE DELETE ON history_entries BEGIN SELECT RAISE(ABORT, 'test failure'); END",
    );
    await expectLater(history.clear(), throwsA(isA<HistoryFailure>()));
    expect(history.items, hasLength(1));
    await db.customStatement('DROP TRIGGER reject_delete');
    await history.clear();
    expect(history.items, isEmpty);
  });

  test('load failure is visible and retry recovers', () async {
    repository.failLoad = true;
    await history.reload();
    expect(history.error, isNotNull);
    expect(history.isLoading, isFalse);
    repository.failLoad = false;
    await history.reload();
    expect(history.error, isNull);
  });

  test(
    'account deletion cascades history but retains shared release metadata',
    () async {
      await history.recordScan(MockCatalog.rumours);
      expect(await auth.deleteAccount(), isNull);
      expect(history.items, isEmpty);
      expect(await db.select(db.historyEntries).get(), isEmpty);
      expect(await db.select(db.albums).get(), hasLength(1));
    },
  );

  test(
    'profile cancellation during a transaction rolls back its insert',
    () async {
      var checks = 0;
      await expectLater(
        repository.record(
          userId: auth.user!.id,
          kind: HistoryKind.scan,
          album: MockCatalog.rumours,
          createdAt: DateTime.now(),
          isCurrent: () => ++checks == 1,
        ),
        throwsA(isA<HistoryCancelled>()),
      );
      expect(await db.select(db.historyEntries).get(), isEmpty);
      expect(await db.select(db.albums).get(), isEmpty);
    },
  );
}
