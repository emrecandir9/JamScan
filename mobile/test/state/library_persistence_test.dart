import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/library_repository.dart';
import 'package:jamscan/data/local/app_database.dart' show AppDatabase;
import 'package:jamscan/data/local/tables.dart' show ListType;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/services/local_auth_service.dart';
import 'package:jamscan/services/password_hasher.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/library_draft.dart';
import 'package:jamscan/state/library_store.dart';

class _Passwords implements PasswordHasher {
  @override
  Future<String> hash(String password) async => 'test-only:$password';
  @override
  Future<bool> verify(String password, String encoded) async =>
      encoded == 'test-only:$password';
}

class _ControlledRepository extends LibraryRepository {
  _ControlledRepository(super.db);
  bool failWrites = false;
  bool failLoads = false;
  Completer<void>? gate;
  Completer<void>? entered;
  @override
  Future<List<AlbumList>> load(int userId) async {
    final pending = gate;
    if (pending != null) {
      gate = null;
      entered?.complete();
      await pending.future;
    }
    if (failLoads) throw StateError('Test read failure');
    return super.load(userId);
  }

  @override
  Future<T> mutate<T>(
    int userId,
    T Function(LibraryDraft) edit, {
    required bool Function() isCurrent,
  }) {
    if (failWrites) return Future.error(StateError('Test write failure'));
    return super.mutate(userId, edit, isCurrent: isCurrent);
  }
}

void main() {
  late Directory directory;
  late File file;
  late AppDatabase db;
  late AuthController auth;
  late LibraryStore store;
  late _ControlledRepository repository;

  void open() {
    db = AppDatabase.withExecutor(NativeDatabase(file));
    auth = AuthController.persistent(
      LocalAuthService(users: db.userDao, passwords: _Passwords()),
    );
    repository = _ControlledRepository(db);
    store = LibraryStore.persistent(auth, repository);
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
    await store.settled;
  }

  Future<void> close() async {
    store.dispose();
    await store.settled;
    auth.dispose();
    await db.close();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jamscan-store-');
    file = File('${directory.path}/library.sqlite');
    open();
    await register('alice');
  });
  tearDown(() async {
    await close();
    await directory.delete(recursive: true);
  });

  test(
    'collections, wishlists and edited entries survive database reopening',
    () async {
      final list = await store.createList('Shelf', ListKind.collection);
      await store.addAlbum(
        listId: list,
        album: MockCatalog.rumours,
        ghost: true,
      );
      final entry = store.listById(list)!.entries.single;
      await store.updateEntry(
        list,
        entry.id,
        notes: 'Keep',
        condition: 'NM',
        lookingFor: 'Blue',
      );
      await store.markOwned(list, entry.id, MediaFormat.vinyl);
      await store.renameList(list, 'My shelf');
      await close();
      open();
      expect(
        await auth.signIn(email: 'alice@example.com', password: 'password123'),
        isNull,
      );
      await store.settled;
      expect(store.lists, hasLength(2));
      final restored = store.listById(list)!;
      expect(restored.name, 'My shelf');
      expect(restored.entries.single.id, entry.id);
      expect(restored.entries.single.notes, 'Keep');
      expect(restored.entries.single.condition, 'NM');
      expect(restored.entries.single.lookingFor, 'Blue');
      expect(restored.entries.single.isGhost, isFalse);
      expect(restored.entries.single.format, MediaFormat.vinyl);
      expect(restored.entries.single.album.id, MockCatalog.rumours.id);
      expect(
        restored.entries.single.album.tracks.length,
        MockCatalog.rumours.tracks.length,
      );
    },
  );

  test('queued duplicate saves create only one album and one entry', () async {
    final list = await store.createList('Shelf', ListKind.collection);
    final results = await Future.wait([
      store.addAlbum(listId: list, album: MockCatalog.rumours),
      store.addAlbum(listId: list, album: MockCatalog.rumours),
    ]);
    expect(results, [AddAlbumResult.added, AddAlbumResult.duplicate]);
    expect(await db.select(db.albums).get(), hasLength(1));
    expect(await db.select(db.listEntries).get(), hasLength(1));
  });

  test(
    'logout clears immediately, guests cannot save, profiles are isolated',
    () async {
      final alice = await store.createList('Private', ListKind.collection);
      await store.addAlbum(listId: alice, album: MockCatalog.rumours);
      final logout = auth.signOut();
      expect(store.lists, isEmpty);
      await logout;
      await expectLater(
        store.createList('Guest', ListKind.collection),
        throwsA(isA<LibraryFailure>()),
      );
      await register('bob');
      expect(store.listsOf(ListKind.collection), isEmpty);
      expect(store.wishlist!.entries, isEmpty);
      await expectLater(
        store.renameList(alice, 'Stolen'),
        throwsA(isA<LibraryFailure>()),
      );
      await store.createList('Bob', ListKind.collection);
      await auth.signOut();
      await auth.signIn(email: 'alice@example.com', password: 'password123');
      await store.settled;
      final restored = store.listsOf(ListKind.collection).single;
      expect(restored.name, 'Private');
      expect(restored.entries, hasLength(1));
    },
  );

  test(
    'a late load never restores the signed-out profile to the screen',
    () async {
      await store.createList('Private', ListKind.collection);
      final gate = Completer<void>();
      repository.gate = gate;
      repository.entered = Completer<void>();
      final loading = store.reload();
      await repository.entered!.future;
      await auth.signOut();
      expect(store.lists, isEmpty);
      gate.complete();
      await loading;
      expect(store.lists, isEmpty);
      expect(store.isLoading, isFalse);
    },
  );

  test(
    'a write interrupted by logout rolls back and never populates guest state',
    () async {
      final gate = Completer<void>();
      repository.gate = gate;
      repository.entered = Completer<void>();
      final write = store.createList('Cancelled', ListKind.collection);
      final failed = expectLater(write, throwsA(isA<LibraryFailure>()));
      await repository.entered!.future;
      await auth.signOut();
      gate.complete();
      await failed;
      expect(store.lists, isEmpty);
      final rows = await db.select(db.lists).get();
      expect(rows.map((row) => row.name), [LibraryStore.wishlistName]);
    },
  );

  test('write failure keeps the visible snapshot and supports retry', () async {
    final list = await store.createList('Original', ListKind.collection);
    repository.failWrites = true;
    await expectLater(
      store.renameList(list, 'Lost'),
      throwsA(isA<LibraryFailure>()),
    );
    expect(store.listById(list)!.name, 'Original');
    repository.failWrites = false;
    await store.renameList(list, 'Saved');
    expect(store.listById(list)!.name, 'Saved');
  });

  test('read errors are exposed and reload can recover', () async {
    repository.failLoads = true;
    await store.reload();
    expect(store.error, isNotNull);
    expect(store.isLoading, isFalse);
    repository.failLoads = false;
    await store.reload();
    expect(store.error, isNull);
  });

  test(
    'bulk saves, copies and moves retain notes and skip existing albums',
    () async {
      final from = await store.createList('Shelf', ListKind.collection);
      final to = store.wishlist!.id;
      await store.addAlbum(
        listId: from,
        album: MockCatalog.rumours,
        ghost: true,
      );
      final bulk = await store.addAlbums(
        listId: from,
        albums: [
          MockCatalog.rumours,
          MockCatalog.blueTrain,
          MockCatalog.blueTrain,
        ],
        format: MediaFormat.cd,
      );
      expect((bulk.transferred, bulk.skipped), (2, 1));
      final entry = store.listById(from)!.entries.first;
      await store.updateEntry(from, entry.id, notes: 'Copy this');
      expect((await store.copyEntries(from, to, {entry.id})).transferred, 1);
      expect(store.listById(to)!.entries.single.notes, 'Copy this');
      expect((await store.moveEntries(from, to, {entry.id})).skipped, 1);
      final other = store.listById(from)!.entries.last;
      expect((await store.moveEntries(from, to, {other.id})).transferred, 1);
      expect(store.listById(from)!.entries, hasLength(1));
      await store.deleteList(from);
      expect(store.listById(from), isNull);
      expect(await db.select(db.listEntries).get(), hasLength(2));
    },
  );
  test(
    'a failed bulk save rolls back entries and newly cached albums',
    () async {
      final list = await store.createList('Shelf', ListKind.collection);
      await db.customStatement("""
      CREATE TRIGGER reject_second_entry BEFORE INSERT ON list_entries
      WHEN (SELECT count(*) FROM list_entries) > 0
      BEGIN SELECT RAISE(ABORT, 'simulated disk write failure'); END
    """);
      await expectLater(
        store.addAlbums(
          listId: list,
          albums: [MockCatalog.rumours, MockCatalog.blueTrain],
          format: MediaFormat.vinyl,
        ),
        throwsA(isA<LibraryFailure>()),
      );
      expect(store.listById(list)!.entries, isEmpty);
      expect(await db.select(db.listEntries).get(), isEmpty);
      expect(await db.select(db.albums).get(), isEmpty);
      await db.customStatement('DROP TRIGGER reject_second_entry');
      await store.addAlbum(listId: list, album: MockCatalog.rumours);
      expect(store.listById(list)!.entries, hasLength(1));
    },
  );

  test('queued duplicate list names are rejected and other profiles can reuse them', () async {
    final first = store.createList('Shelf', ListKind.collection);
    final duplicate = expectLater(
      store.createList(' shelf ', ListKind.collection),
      throwsA(isA<LibraryFailure>()),
    );
    await first;
    await duplicate;
    expect(store.listsOf(ListKind.collection), hasLength(1));
    await auth.signOut();
    await register('bob');
    await store.createList('Shelf', ListKind.collection);
    expect(store.listsOf(ListKind.collection).single.name, 'Shelf');
  });

  group('one wishlist (S3-01)', () {
    Future<void> reopen() async {
      await close();
      open();
      await auth.signIn(email: 'alice@example.com', password: 'password123');
      await store.settled;
    }

    test(
      'a new account gets one, and it is the same after reopening',
      () async {
        final id = store.wishlist!.id;
        expect(store.wishlist!.name, LibraryStore.wishlistName);
        await store.addAlbum(listId: id, album: MockCatalog.rumours);

        await reopen();

        expect(store.listsOf(ListKind.wishlist), hasLength(1));
        expect(store.wishlist!.id, id);
        expect(store.wishlist!.containsAlbum(MockCatalog.rumours.id), isTrue);
      },
    );

    test('no second one can be created and it cannot be deleted', () async {
      final id = store.wishlist!.id;
      expect(await store.createList('More', ListKind.wishlist), id);
      await expectLater(store.deleteList(id), throwsA(isA<LibraryFailure>()));
      expect(store.listsOf(ListKind.wishlist).single.id, id);
    });

    test('an account saved without a wishlist gets one', () async {
      await store.createList('Shelf', ListKind.collection);
      await (db.delete(
        db.lists,
      )..where((row) => row.id.equals(int.parse(store.wishlist!.id)))).go();

      await reopen();

      expect(store.listsOf(ListKind.wishlist), hasLength(1));
      expect(store.listsOf(ListKind.collection).single.name, 'Shelf');
    });

    test('several saved wishlists become one, keeping albums and notes', () async {
      final first = store.wishlist!.id;
      await store.addAlbum(listId: first, album: MockCatalog.rumours);
      await store.updateEntry(
        first,
        store.wishlist!.entries.single.id,
        notes: 'Mono',
      );
      // As S3-05 allowed: a second wishlist with one shared album.
      final userId = auth.user!.id;
      final second =
          '${await repository.scoped.createList(userId: userId, name: 'Birthday', type: ListType.wishlist)}';
      await repository.mutate(userId, (draft) {
        draft.addAlbum(listId: second, album: MockCatalog.rumours);
        draft.addAlbum(listId: second, album: MockCatalog.blueTrain);
        for (final entry in draft.listById(second)!.entries) {
          draft.updateEntry(second, entry.id, notes: 'For Sam');
        }
      }, isCurrent: () => true);

      await reopen();

      expect(store.listsOf(ListKind.wishlist).single.id, first);
      final notes = {
        for (final entry in store.wishlist!.entries)
          entry.album.id: entry.notes,
      };
      expect(notes, {
        MockCatalog.rumours.id: 'Mono\nFor Sam',
        MockCatalog.blueTrain.id: 'For Sam',
      });
      expect(await db.select(db.listEntries).get(), hasLength(2));
    });
  });
}
