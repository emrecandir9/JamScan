import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import 'daos/album_dao.dart';
import 'daos/list_dao.dart';
import 'tables.dart';
import 'daos/user_dao.dart';
import 'daos/session_dao.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    Users,
    Lists,
    Albums,
    Tracks,
    ListEntries,
    HistoryEntries,
    LocalSessions,
  ],
  daos: [AlbumDao, ListDao, UserDao, SessionDao],
)
class AppDatabase extends _$AppDatabase {
  /// Opens the on-device SQLite file. Used by the application.
  AppDatabase() : super(driftDatabase(name: 'jamscan'));

  /// Opens an explicit executor. Used by tests with an in-memory database.
  AppDatabase.withExecutor(super.executor);

  /// Version history:
  /// 1. Initial model (S1-06).
  /// 2. Extended Discogs metadata on albums and tracks (S2-05).
  /// 3. Persistent library and history fields (S3-05).
  /// 4. Local session taken digests (S3-05).

  @override
  int get schemaVersion => 4;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await m.addColumn(albums, albums.coverUrl);
        await m.addColumn(albums, albums.label);
        await m.addColumn(albums, albums.catalogNumber);
        await m.addColumn(albums, albums.genres);
        await m.addColumn(albums, albums.styles);
        await m.addColumn(albums, albums.rating);
        await m.addColumn(albums, albums.previewStatus);
        await m.addColumn(tracks, tracks.positionLabel);
        await m.addColumn(tracks, tracks.durationSeconds);
      }
      if (from < 3) {
        await m.addColumn(listEntries, listEntries.isGhost);
        await m.addColumn(listEntries, listEntries.lookingFor);
        await m.addColumn(historyEntries, historyEntries.afterFailedScan);
      }
      if (from < 4) {
        await m.createTable(localSessions);
      }
    },
    beforeOpen: (details) async {
      // SQLite does not enforce foreign keys unless this is enabled per
      // connection. Cascading deletes depend on it.
      await customStatement('PRAGMA foreign_keys = ON');
    },
  );
}
