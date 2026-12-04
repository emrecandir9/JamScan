import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/library_store.dart';

void main() {
  late LibraryStore store;

  setUp(() async {
    final auth = AuthController.mock();
    await auth.register(
      displayName: 'Tester',
      email: 'tester@example.com',
      password: 'password123',
    );
    store = LibraryStore(auth);
  });

  test('addAlbums adds owned entries and skips duplicates', () {
    final id = store.createList('Shelf', ListKind.collection);
    store.addAlbum(
      listId: id,
      album: MockCatalog.rumours,
      format: MediaFormat.cd,
    );
    var notifications = 0;
    store.addListener(() => notifications++);

    final result = store.addAlbums(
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

  test('addAlbums turns a wanted (ghost) entry into an owned copy', () {
    final id = store.createList('Shelf', ListKind.collection);
    store.addAlbum(listId: id, album: MockCatalog.rumours, ghost: true);

    final result = store.addAlbums(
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

  test('addAlbums on a missing list does nothing', () {
    final result = store.addAlbums(
      listId: 'nope',
      albums: [MockCatalog.rumours],
      format: MediaFormat.vinyl,
    );
    expect((result.transferred, result.skipped), (0, 0));
  });
}
