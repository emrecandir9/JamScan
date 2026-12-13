import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/data/cover_cache.dart';
import 'package:jamscan/data/local/app_database.dart' hide Album;
import 'package:jamscan/data/local/tables.dart';
import 'package:jamscan/data/release_metadata.dart';
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';

import '../support/test_database.dart';

/// A minimal JPEG header followed by [size] bytes of padding.
Uint8List jpeg([int size = 100]) =>
    Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(size, 0)]);

Album album(String id, {String? cover}) {
  const base = MockCatalog.kindOfBlue;
  return Album(
    id: id,
    title: 'Album $id',
    artist: base.artist,
    year: base.year,
    format: base.format,
    formatDescription: base.formatDescription,
    pressingFormat: base.pressingFormat,
    label: base.label,
    catalogNumber: base.catalogNumber,
    country: base.country,
    genres: base.genres,
    tracks: base.tracks,
    coverUrl: cover ?? 'https://i.discogs.com/$id.jpg',
  );
}

void main() {
  late Directory dir;
  late List<Uri> requests;
  late Map<String, http.Response Function()> responses;
  late DateTime now;
  late List<(String, String?)> stored;

  MockClient client() => MockClient((request) async {
    requests.add(request.url);
    final respond = responses[request.url.toString()];
    return respond == null ? http.Response.bytes(jpeg(), 200) : respond();
  });

  CoverCache cache({
    int maxBytes = CoverCache.defaultMaxBytes,
    Set<String> protectedIds = const {},
    http.Client? httpClient,
  }) {
    final cache = CoverCache(
      directory: () async => dir,
      client: httpClient ?? client(),
      maxBytes: maxBytes,
      protectedAlbumIds: () async => protectedIds,
      storePath: (id, path) async => stored.add((id, path)),
      clock: () => now,
    );
    addTearDown(cache.dispose);
    return cache;
  }

  List<String> files() =>
      dir.listSync().map((f) => f.uri.pathSegments.last).toList()..sort();

  setUp(() {
    dir = Directory.systemTemp.createTempSync('covers_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    requests = [];
    responses = {};
    now = DateTime(2026, 12, 1, 12);
    stored = [];
  });

  test('downloads a cover once and records its path', () async {
    final covers = cache();
    final a = album('123');

    expect(covers.fileFor(a), isNull);
    final file = await covers.ensure(a);
    final again = await covers.ensure(a);

    expect(requests, hasLength(1));
    expect(file, isNotNull);
    expect(again!.path, file!.path);
    expect(file.readAsBytesSync(), jpeg());
    expect(covers.fileFor(a)!.path, file.path);
    final name = file.uri.pathSegments.last;
    expect(name, startsWith('123-'));
    expect(stored, [('123', 'covers/$name')]);
  });

  test('requests made at the same time share one download', () async {
    final covers = cache();
    final a = album('1');

    await Future.wait([covers.ensure(a), covers.ensure(a), covers.ensure(a)]);

    expect(requests, hasLength(1));
    expect(covers.length, 1);
  });

  test('covers stay available offline after a restart', () async {
    await cache().ensure(album('42'));

    final offline = cache(
      httpClient: MockClient((_) async => throw const SocketException('off')),
    );
    await offline.init();

    expect(offline.fileFor(album('42')), isNotNull);
    expect(await offline.ensure(album('42')), isNotNull);
  });

  test('albums without an HTTPS cover are not stored', () async {
    final covers = cache();

    expect(
      await covers.ensure(album('1', cover: 'http://x.test/a.jpg')),
      isNull,
    );
    expect(await covers.ensure(album('2', cover: '')), isNull);
    expect(requests, isEmpty);
  });

  test('failed downloads leave no file and are retried later', () async {
    final a = album('7');
    final url = a.coverUrl!;
    final covers = cache();

    responses[url] = () => http.Response('missing', 404);
    expect(await covers.ensure(a), isNull);
    responses[url] = () => http.Response('<html>', 200);
    expect(await covers.ensure(a), isNull, reason: 'waits before retrying');
    expect(requests, hasLength(1));

    now = now.add(const Duration(minutes: 6));
    expect(await covers.ensure(a), isNull, reason: 'not an image');
    expect(requests, hasLength(2));
    expect(files(), isEmpty);

    now = now.add(const Duration(minutes: 6));
    responses.remove(url);
    expect(await covers.ensure(a), isNotNull);
  });

  test('a changed cover URL replaces the old file', () async {
    final covers = cache();
    final old = await covers.ensure(
      album('5', cover: 'https://i.test/old.jpg'),
    );
    final fresh = await covers.ensure(
      album('5', cover: 'https://i.test/new.jpg'),
    );

    expect(old!.existsSync(), isFalse);
    expect(fresh!.existsSync(), isTrue);
    expect(covers.length, 1);
  });

  test('cleanup removes the least recently viewed unsaved covers', () async {
    // Each cover is 104 bytes; the limit fits two.
    final covers = cache(maxBytes: 250, protectedIds: {'saved'});
    await covers.ensure(album('saved'));
    now = now.add(const Duration(minutes: 1));
    await covers.ensure(album('old'));
    now = now.add(const Duration(minutes: 1));
    await covers.ensure(album('recent'));

    expect(covers.fileFor(album('saved')), isNotNull);
    expect(covers.fileFor(album('old')), isNull);
    expect(covers.fileFor(album('recent')), isNotNull);
    expect(covers.totalBytes, lessThanOrEqualTo(250));
    expect(stored.last, ('old', null));
  });

  test('viewing a cover again keeps it longer', () async {
    final covers = cache(maxBytes: 250);
    await covers.ensure(album('a'));
    now = now.add(const Duration(minutes: 1));
    await covers.ensure(album('b'));
    now = now.add(const Duration(minutes: 1));
    await covers.ensure(album('a')); // viewed again
    now = now.add(const Duration(minutes: 1));
    await covers.ensure(album('c'));

    expect(covers.fileFor(album('a')), isNotNull);
    expect(covers.fileFor(album('b')), isNull);
  });

  test('saved albums are kept even above the limit', () async {
    final covers = cache(maxBytes: 50, protectedIds: {'1', '2'});
    await covers.ensure(album('1'));
    await covers.ensure(album('2'));

    expect(covers.length, 2);
  });

  test('evict removes a damaged cover', () async {
    final covers = cache();
    final file = await covers.ensure(album('9'));

    await covers.evict(album('9'));

    expect(file!.existsSync(), isFalse);
    expect(covers.fileFor(album('9')), isNull);
    expect(stored.last, ('9', null));
  });

  test('leftovers of interrupted downloads are removed on start', () async {
    File('${dir.path}/1-abc.img.part').writeAsBytesSync([1, 2, 3]);

    await cache().init();

    expect(files(), isEmpty);
  });

  test('a disabled cache never downloads', () async {
    final covers = CoverCache.disabled();
    addTearDown(covers.dispose);

    expect(await covers.ensure(album('1')), isNull);
    expect(covers.isReady, isFalse);
  });

  test('looksLikeImage accepts image headers only', () {
    expect(looksLikeImage(jpeg()), isTrue);
    expect(
      looksLikeImage(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D])),
      isTrue,
    );
    expect(looksLikeImage(Uint8List.fromList('<html>'.codeUnits)), isFalse);
    expect(looksLikeImage(Uint8List(0)), isFalse);
  });

  group('cover_path in the database', () {
    test('is set and cleared, and kept when metadata is refreshed', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final release = ReleaseMetadata.fromJson({
        'discogs_id': 77,
        'artist': 'Artist',
        'title': 'Title',
        'cover_url': 'https://i.discogs.com/77.jpg',
      });
      await db.albumDao.saveRelease(release, fetchedAt: now);

      await db.albumDao.setCoverPath('77', 'covers/77-x.img');
      await db.albumDao.saveRelease(release, fetchedAt: now);
      expect(
        (await db.albumDao.findByReleaseId('77'))!.coverPath,
        'covers/77-x.img',
      );

      await db.albumDao.setCoverPath('77', null);
      expect((await db.albumDao.findByReleaseId('77'))!.coverPath, isNull);
    });

    test('saved album ids cover the lists of every profile', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      Future<int> saveAlbum(int id) => db.albumDao.saveRelease(
        ReleaseMetadata.fromJson({
          'discogs_id': id,
          'artist': 'Artist',
          'title': 'Title $id',
        }),
        fetchedAt: now,
      );
      final inA = await saveAlbum(1);
      final inB = await saveAlbum(2);
      await saveAlbum(3); // cached, but in no list
      Future<int> listFor(String email) async {
        final user = await db
            .into(db.users)
            .insert(
              UsersCompanion.insert(
                displayName: email,
                email: email,
                passwordHash: 'x',
              ),
            );
        return db
            .into(db.lists)
            .insert(
              ListsCompanion.insert(
                userId: user,
                name: 'Crate',
                type: ListType.collection,
              ),
            );
      }

      final listA = await listFor('a@test');
      final listB = await listFor('b@test');
      await db
          .into(db.listEntries)
          .insert(ListEntriesCompanion.insert(listId: listA, albumId: inA));
      await db
          .into(db.listEntries)
          .insert(ListEntriesCompanion.insert(listId: listB, albumId: inB));

      expect(await db.albumDao.savedAlbumIds(), {'1', '2'});
    });
  });
}
