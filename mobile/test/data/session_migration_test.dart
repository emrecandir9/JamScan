import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/local/app_database.dart';

import '../generated_migrations/schema.dart';
import '../generated_migrations/schema_v3.dart' as v3;

void main() {
  test(
    'v3 to v4 preserves personal data and creates an empty session table',
    () async {
      final verifier = SchemaVerifier(GeneratedHelper());
      final schema = await verifier.schemaAt(3);
      final oldDb = v3.DatabaseAtV3(schema.newConnection());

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
        INSERT INTO lists (id, user_id, name, type)
        VALUES (1, 1, 'My collection', 'collection')
      ''');

        await oldDb.customStatement('''
        INSERT INTO list_entries
          (id, list_id, album_id, notes, is_ghost, looking_for)
        VALUES (1, 1, 1, 'Keep this note', 1, 'First pressing')
      ''');

        await oldDb.customStatement('''
        INSERT INTO history_entries
          (id, user_id, album_id, kind, query_text, after_failed_scan)
        VALUES (1, 1, 1, 'manualSearch', 'Abbey Road', 1)
      ''');
      } finally {
        await oldDb.close();
      }

      final db = AppDatabase.withExecutor(schema.newConnection());
      addTearDown(db.close);

      // Opening the database runs the application's v3-to-v4 migration.
      final user = await db.select(db.users).getSingle();
      final list = await db.select(db.lists).getSingle();
      final entry = await db.select(db.listEntries).getSingle();
      final history = await db.select(db.historyEntries).getSingle();

      expect(user.id, 1);
      expect(user.email, 'collector@example.invalid');
      expect(user.passwordHash, 'test-only');

      expect(list.userId, user.id);
      expect(list.name, 'My collection');

      expect(entry.listId, list.id);
      expect(entry.albumId, 1);
      expect(entry.notes, 'Keep this note');
      expect(entry.isGhost, isTrue);
      expect(entry.lookingFor, 'First pressing');

      expect(history.userId, user.id);
      expect(history.albumId, 1);
      expect(history.queryText, 'Abbey Road');
      expect(history.afterFailedScan, isTrue);

      // Upgrading must not silently sign anyone in.
      expect(await db.select(db.localSessions).get(), isEmpty);

      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.data.values.single, 4);

      final violations = await db
          .customSelect('PRAGMA foreign_key_check')
          .get();
      expect(violations, isEmpty);

      await db.validateDatabaseSchema();
    },
  );
}
