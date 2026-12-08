import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/library_store.dart';

void main() async {
  late LibraryStore store;

  setUp(() async {
    final auth = AuthController.mock();
    await auth.register(
      displayName: 'Tester',
      email: 'tester@example.com',
      password: 'password123',
    );
    store = LibraryStore.mock(auth);
  });

  test('addAlbums adds owned entries and skips duplicates', () async {
    final id = await store.createList('Shelf', ListKind.collection);
    await store.addAlbum(
      listId: id,
      album: MockCatalog.rumours,
      format: MediaFormat.cd,
    );
    var notifications = 0;
    store.addListener(() => notifications++);

    final result = await store.addAlbums(
      listId: id,
      albums: [
        MockCatalog.rumours,
        MockCatalog.blueTrain,
        MockCatalog.blueTrain,
      ],
      format: MediaFormat.vinyl,
    );

    expect(result.transferred, 1);
    expect(result.skipped, 2);
    expect(notifications, 1);
    final entries = store.listById(id)!.entries;
    expect(entries, hasLength(2));
    final entry = entries.firstWhere(
      (e) => e.album.id == MockCatalog.blueTrain.id,
    );
    expect(entry.format, MediaFormat.vinyl);
    expect(entry.isGhost, isFalse);
    expect(entries.first, same(entry));
  });

  test('addAlbums turns a wanted (ghost) entry into an owned copy', () async {
    final id = await store.createList('Shelf', ListKind.collection);
    await store.addAlbum(listId: id, album: MockCatalog.rumours, ghost: true);

    final result = await store.addAlbums(
      listId: id,
      albums: [MockCatalog.rumours],
      format: MediaFormat.vinyl,
    );

    expect((result.transferred, result.skipped), (1, 0));
    final entries = store.listById(id)!.entries;
    expect(entries, hasLength(1));
    expect(entries.single.isGhost, isFalse);
    expect(entries.single.format, MediaFormat.vinyl);
  });

  test('addAlbums on a missing list does nothing', () async {
    final result = await store.addAlbums(
      listId: 'nope',
      albums: [MockCatalog.rumours],
      format: MediaFormat.vinyl,
    );
    expect((result.transferred, result.skipped), (0, 0));
  });
}
