import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';

import '../generated_migrations/schema.dart';
import '../generated_migrations/schema_v2.dart' as v2;

void main() {
  test('v2 to v4 preserves personal data and adds defaults', () async {
    final verifier = SchemaVerifier(GeneratedHelper());
    final schema = await verifier.schemaAt(2);
    final oldDb = v2.DatabaseAtV2(schema.newConnection());

    try {
      await oldDb.customStatement('''
        INSERT INTO users (id, display_name, email, password_hash)
        VALUES (1, 'Collector', 'collector@example.invalid', 'test-only')
      ''');

      await oldDb.customStatement('''
        INSERT INTO albums (id, release_id, artist, title)
        VALUES (1, '7964182', 'The Beatles', 'Abbey Road')
      ''');

      await oldDb.customStatement('''
        INSERT INTO tracks (album_id, position, title)
        VALUES (1, 1, 'Come Together')
      ''');

      await oldDb.customStatement('''
        INSERT INTO lists (id, user_id, name, type)
        VALUES (1, 1, 'My collection', 'collection')
      ''');

      await oldDb.customStatement('''
        INSERT INTO lists (id, user_id, name, type)
        VALUES (2, 1, 'My wishlist', 'wishlist')
      ''');

      await oldDb.customStatement('''
        INSERT INTO list_entries
          (id, list_id, album_id, owned_format, notes)
        VALUES (1, 1, 1, 'vinyl', 'Keep this note')
      ''');

      await oldDb.customStatement('''
        INSERT INTO list_entries (id, list_id, album_id)
        VALUES (2, 2, 1)
      ''');

      await oldDb.customStatement('''
        INSERT INTO history_entries
          (id, user_id, album_id, kind, query_text)
        VALUES (1, 1, 1, 'manualSearch', 'Abbey Road')
      ''');
    } finally {
      await oldDb.close();
    }

    final db = AppDatabase.withExecutor(schema.newConnection());
    addTearDown(db.close);

    // Opening the current database runs its real upgrade migration.
    final users = await db.select(db.users).get();
    final lists = await db.select(db.lists).get();
    final entries = await db.select(db.listEntries).get();
    final history = await db.select(db.historyEntries).getSingle();
    final album = await db.albumDao.getAlbumWithTracks(1);

    expect(users.single.id, 1);
    expect(users.single.email, 'collector@example.invalid');
    expect(users.single.passwordHash, 'test-only');

    expect(
      lists.map((list) => list.name),
      unorderedEquals(['My collection', 'My wishlist']),
    );
    expect(lists.every((list) => list.userId == 1), isTrue);

    expect(entries, hasLength(2));
    final owned = entries.singleWhere((entry) => entry.id == 1);
    expect(owned.notes, 'Keep this note');
    expect(owned.ownedFormat, 'vinyl');
    expect(entries.every((entry) => entry.albumId == 1), isTrue);
    expect(entries.every((entry) => !entry.isGhost), isTrue);
    expect(entries.every((entry) => entry.lookingFor.isEmpty), isTrue);

    expect(history.userId, 1);
    expect(history.albumId, 1);
    expect(history.queryText, 'Abbey Road');
    expect(history.afterFailedScan, isFalse);

    expect(album, isNotNull);
    expect(album!.album.title, 'Abbey Road');
    expect(album.tracks.single.title, 'Come Together');

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.data.values.single, 4);

    final violations = await db.customSelect('PRAGMA foreign_key_check').get();
    expect(violations, isEmpty);

    // Compare the migrated structure with a freshly created current schema.
    await db.validateDatabaseSchema();
  });
}
