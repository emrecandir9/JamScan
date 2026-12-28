import 'package:drift/drift.dart';

import '../models/album.dart' as model;
import '../models/history.dart' as model;
import 'local/album_mapping.dart';
import 'local/app_database.dart';
import 'local/saved_album_writer.dart';
import 'local/tables.dart';

class HistoryCancelled implements Exception {}

/// Every read and delete is scoped to the authenticated profile ID.
class HistoryRepository {
  HistoryRepository(this.db);
  final AppDatabase db;

  Future<List<model.HistoryItem>> load(int? userId) async {
    if (userId == null) return [];
    return db.transaction(() async {
      final rows =
          await (db.select(db.historyEntries)
                ..where((row) => row.userId.equals(userId))
                ..orderBy([
                  (row) => OrderingTerm.desc(row.createdAt),
                  (row) => OrderingTerm.desc(row.id),
                ]))
              .get();
      final albums = <int, model.Album?>{};
      final result = <model.HistoryItem>[];
      for (final row in rows) {
        final albumId = row.albumId;
        if (albumId != null && !albums.containsKey(albumId)) {
          albums[albumId] = (await db.albumDao.getAlbumWithTracks(albumId))
              ?.toViewModel();
        }
        result.add(
          model.HistoryItem(
            id: '${row.id}',
            kind: row.kind == HistoryKind.scan
                ? model.HistoryKind.scan
                : model.HistoryKind.search,
            createdAt: row.createdAt,
            album: albums[albumId],
            query: row.queryText,
            afterFailedScan: row.afterFailedScan,
          ),
        );
      }
      return result;
    });
  }

  Future<int?> record({
    required int? userId,
    required model.HistoryKind kind,
    model.Album? album,
    String? query,
    bool afterFailedScan = false,
    required DateTime createdAt,
    required bool Function() isCurrent,
  }) async {
    if (userId == null) return null;
    return db.transaction(() async {
      if (!isCurrent()) throw HistoryCancelled();
      final albumId = album == null
          ? null
          : await SavedAlbumWriter(db).save(album);
      final id = await db
          .into(db.historyEntries)
          .insert(
            HistoryEntriesCompanion.insert(
              userId: userId,
              kind: kind == model.HistoryKind.scan
                  ? HistoryKind.scan
                  : HistoryKind.manualSearch,
              albumId: Value(albumId),
              queryText: Value(query?.trim()),
              afterFailedScan: Value(afterFailedScan),
              createdAt: Value(createdAt),
            ),
          );
      if (!isCurrent()) throw HistoryCancelled();
      return id;
    });
  }

  Future<int> remove({
    required int? userId,
    required int entryId,
    required bool Function() isCurrent,
  }) async {
    if (userId == null) return 0;
    return db.transaction(() async {
      if (!isCurrent()) throw HistoryCancelled();
      final count =
          await (db.delete(db.historyEntries)..where(
                (row) => row.userId.equals(userId) & row.id.equals(entryId),
              ))
              .go();
      if (!isCurrent()) throw HistoryCancelled();
      return count;
    });
  }

  Future<int> clear({
    required int? userId,
    required bool Function() isCurrent,
  }) async {
    if (userId == null) return 0;
    return db.transaction(() async {
      if (!isCurrent()) throw HistoryCancelled();
      final count = await (db.delete(
        db.historyEntries,
      )..where((row) => row.userId.equals(userId))).go();
      if (!isCurrent()) throw HistoryCancelled();
      return count;
    });
  }
}
