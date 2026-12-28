import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';
import 'package:jamscan/data/local/daos/profile_library_dao.dart';
import 'package:jamscan/data/local/tables.dart';

void main() {
  late AppDatabase db;
  late ProfileLibraryDao library;
  late int alice;
  late int bob;
  late int album;
  var databaseClosed = false;

  setUp(() async {
    databaseClosed = false;
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    library = ProfileLibraryDao(db);
    alice = await db.userDao.createUser(
      displayName: 'Alice',
      email: 'alice@example.com',
      passwordHash: 'test-hash',
    );
    bob = await db.userDao.createUser(
      displayName: 'Bob',
      email: 'bob@example.com',
      passwordHash: 'test-hash',
    );
    album = await db
        .into(db.albums)
        .insert(
          AlbumsCompanion.insert(
            artist: 'Artist',
            title: 'Album',
            releaseId: const Value('123'),
          ),
        );
  });

  tearDown(() async {
    if (!databaseClosed) await db.close();
    databaseClosed = true;
  });

  Future<int> makeList(int owner, {ListType type = ListType.collection}) async {
    return (await library.createList(
      userId: owner,
      name: ' My list ',
      type: type,
    ))!;
  }

  test('collections and wishlists belong to their profile', () async {
    await makeList(alice);
    await makeList(alice, type: ListType.wishlist);
    await makeList(bob);
    final mine = await library.listsFor(alice);
    expect(mine, hasLength(2));
    expect(mine.map((row) => row.type), containsAll(ListType.values));
    expect(
      mine.every((row) => row.userId == alice && row.name == 'My list'),
      isTrue,
    );
    expect(await library.listsFor(bob), hasLength(1));
  });

  test(
    'duplicate save preserves the original entry and personal details',
    () async {
      final list = await makeList(alice);
      final first = await library.saveAlbum(
        userId: alice,
        listId: list,
        albumId: album,
        isGhost: true,
        notes: 'Keep me',
        lookingFor: 'First pressing',
      );
      final second = await library.saveAlbum(
        userId: alice,
        listId: list,
        albumId: album,
        ownedFormat: 'CD',
        notes: 'Overwrite',
      );
      expect(second, first);
      final rows = await library.entriesForList(userId: alice, listId: list);
      expect(rows, hasLength(1));
      expect(rows.single.entry.notes, 'Keep me');
      expect(rows.single.entry.isGhost, isTrue);
      expect(rows.single.entry.lookingFor, 'First pressing');
      expect(rows.single.album.title, 'Album');
    },
  );

  test(
    'another profile cannot read or change a known list or entry ID',
    () async {
      final list = await makeList(alice);
      final entry = (await library.saveAlbum(
        userId: alice,
        listId: list,
        albumId: album,
      ))!;
      expect(await library.entriesForList(userId: bob, listId: list), isEmpty);
      expect(
        await library.saveAlbum(userId: bob, listId: list, albumId: album),
        isNull,
      );
      expect(
        await library.renameList(userId: bob, listId: list, name: 'Stolen'),
        isFalse,
      );
      expect(
        await library.updateEntry(
          userId: bob,
          listId: list,
          entryId: entry,
          notes: const Value('Stolen'),
        ),
        isFalse,
      );
      expect(
        await library.removeEntries(
          userId: bob,
          listId: list,
          entryIds: {entry},
        ),
        0,
      );
      expect(await library.deleteList(userId: bob, listId: list), isFalse);
      final ownList = await makeList(bob);
      expect(
        await library.updateEntry(
          userId: bob,
          listId: ownList,
          entryId: entry,
          notes: const Value('Stolen'),
        ),
        isFalse,
      );
      expect(
        await library.removeEntries(
          userId: bob,
          listId: ownList,
          entryIds: {entry},
        ),
        0,
      );
      expect((await library.listsFor(alice)).single.name, 'My list');
      expect(
        (await library.entriesForList(
          userId: alice,
          listId: list,
        )).single.entry.notes,
        isNull,
      );
    },
  );

  test('guests cannot read or persist account-scoped lists', () async {
    final list = await makeList(alice);
    final entry = (await library.saveAlbum(
      userId: alice,
      listId: list,
      albumId: album,
    ))!;
    expect(await library.listsFor(null), isEmpty);
    expect(
      await library.createList(
        userId: null,
        name: 'Guest',
        type: ListType.collection,
      ),
      isNull,
    );
    expect(await library.entriesForList(userId: null, listId: list), isEmpty);
    expect(
      await library.saveAlbum(userId: null, listId: list, albumId: album),
      isNull,
    );
    expect(
      await library.renameList(userId: null, listId: list, name: 'Guest'),
      isFalse,
    );
    expect(
      await library.updateEntry(
        userId: null,
        listId: list,
        entryId: entry,
        notes: const Value('Guest'),
      ),
      isFalse,
    );
    expect(
      await library.removeEntries(
        userId: null,
        listId: list,
        entryIds: {entry},
      ),
      0,
    );
    expect(await library.deleteList(userId: null, listId: list), isFalse);
    expect(await db.select(db.lists).get(), hasLength(1));
    expect(await db.select(db.listEntries).get(), hasLength(1));
  });

  test(
    'owner can edit, mark owned, clear notes and delete with cascade',
    () async {
      final list = await makeList(alice);
      final entry = (await library.saveAlbum(
        userId: alice,
        listId: list,
        albumId: album,
        isGhost: true,
        notes: 'Wanted',
      ))!;
      expect(
        await library.renameList(
          userId: alice,
          listId: list,
          name: ' Renamed ',
        ),
        isTrue,
      );
      expect(
        await library.updateEntry(
          userId: alice,
          listId: list,
          entryId: entry,
          isGhost: const Value(false),
          ownedFormat: const Value('vinyl'),
          notes: const Value(null),
        ),
        isTrue,
      );
      final saved = (await library.entriesForList(
        userId: alice,
        listId: list,
      )).single.entry;
      expect(saved.isGhost, isFalse);
      expect(saved.ownedFormat, 'vinyl');
      expect(saved.notes, isNull);
      expect((await library.listsFor(alice)).single.name, 'Renamed');
      expect(await library.deleteList(userId: alice, listId: list), isTrue);
      expect(await db.select(db.listEntries).get(), isEmpty);
      expect(await db.select(db.albums).get(), hasLength(1));
    },
  );

  test('saved library survives closing and reopening a file database', () async {
    // Close the fixture first so only one database instance is open at a time.
    await db.close();
    databaseClosed = true;
    final directory = await Directory.systemTemp.createTemp('jamscan-library-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/library.sqlite');
    db = AppDatabase.withExecutor(NativeDatabase(file));
    databaseClosed = false;
    library = ProfileLibraryDao(db);
    final owner = await db.userDao.createUser(
      displayName: 'Offline',
      email: 'offline@example.com',
      passwordHash: 'test-hash',
    );
    final release = await db
        .into(db.albums)
        .insert(
          AlbumsCompanion.insert(artist: 'Artist', title: 'Offline album'),
        );
    final list = await makeList(owner, type: ListType.wishlist);
    await library.saveAlbum(
      userId: owner,
      listId: list,
      albumId: release,
      notes: 'Stored on disk',
      lookingFor: 'Blue edition',
    );
    await db.close();
    databaseClosed = true;
    db = AppDatabase.withExecutor(NativeDatabase(file));
    databaseClosed = false;
    library = ProfileLibraryDao(db);
    expect((await library.listsFor(owner)).single.type, ListType.wishlist);
    final restored = (await library.entriesForList(
      userId: owner,
      listId: list,
    )).single;
    expect(restored.album.title, 'Offline album');
    expect(restored.entry.notes, 'Stored on disk');
    expect(restored.entry.lookingFor, 'Blue edition');
    // Windows requires closing the connection before deleting its directory.
    await db.close();
    databaseClosed = true;
  });
}
