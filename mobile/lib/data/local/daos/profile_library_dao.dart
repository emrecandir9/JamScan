import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables.dart';
import 'list_dao.dart';

/// The supplied profile ID must come from the authenticated controller.
/// Null represents a guest. Never take it from a route or an editable form.
class ProfileLibraryDao {
  ProfileLibraryDao(this._db);

  final AppDatabase _db;

  Future<List<AlbumList>> listsFor(int? userId) async {
    if (userId == null) return [];
    return (_db.select(_db.lists)
          ..where((row) => row.userId.equals(userId))
          ..orderBy([(row) => OrderingTerm.asc(row.id)]))
        .get();
  }

  Future<AlbumList?> _ownedList(int? userId, int listId) async {
    if (userId == null) return null;
    return (_db.select(_db.lists)
          ..where((row) => row.id.equals(listId) & row.userId.equals(userId)))
        .getSingleOrNull();
  }

  String _name(String value) {
    final name = value.trim();
    if (name.isEmpty || name.length > 100) {
      throw ArgumentError.value(value, 'name', 'Use 1 to 100 characters');
    }
    return name;
  }

  Future<int?> createList({
    required int? userId,
    required String name,
    required ListType type,
  }) async {
    if (userId == null) return null;
    return _db.listDao.createList(
      userId: userId,
      name: _name(name),
      type: type,
    );
  }

  Future<bool> renameList({
    required int? userId,
    required int listId,
    required String name,
  }) async {
    if (userId == null) return false;
    final changed =
        await (_db.update(_db.lists)..where(
              (row) => row.id.equals(listId) & row.userId.equals(userId),
            ))
            .write(ListsCompanion(name: Value(_name(name))));
    return changed == 1;
  }

  Future<bool> deleteList({required int? userId, required int listId}) async {
    if (userId == null) return false;
    return await (_db.delete(_db.lists)..where(
              (row) => row.id.equals(listId) & row.userId.equals(userId),
            ))
            .go() ==
        1;
  }

  Future<List<ListEntryWithAlbum>> entriesForList({
    required int? userId,
    required int listId,
  }) => _db.transaction(() async {
    if (await _ownedList(userId, listId) == null) return [];
    return _db.listDao.entriesForList(listId);
  });

  /// Returns an existing entry unchanged on duplicates, or null if inaccessible.
  /// Ownership checks and insertion share the same transaction.
  Future<int?> saveAlbum({
    required int? userId,
    required int listId,
    required int albumId,
    String? ownedFormat,
    bool isGhost = false,
    String? condition,
    String? notes,
    String lookingFor = '',
  }) => _db.transaction(() async {
    if (await _ownedList(userId, listId) == null) return null;
    final existing =
        await (_db.select(_db.listEntries)..where(
              (row) => row.listId.equals(listId) & row.albumId.equals(albumId),
            ))
            .getSingleOrNull();
    if (existing != null) return existing.id;
    return _db
        .into(_db.listEntries)
        .insert(
          ListEntriesCompanion.insert(
            listId: listId,
            albumId: albumId,
            ownedFormat: Value(isGhost ? null : ownedFormat),
            isGhost: Value(isGhost),
            condition: Value(condition),
            notes: Value(notes),
            lookingFor: Value(lookingFor),
          ),
        );
  });

  /// Absent values preserve fields; Value(null) clears a nullable field.
  Future<bool> updateEntry({
    required int? userId,
    required int listId,
    required int entryId,
    Value<String?> ownedFormat = const Value.absent(),
    Value<bool> isGhost = const Value.absent(),
    Value<String?> condition = const Value.absent(),
    Value<String?> notes = const Value.absent(),
    Value<String> lookingFor = const Value.absent(),
  }) => _db.transaction(() async {
    if (await _ownedList(userId, listId) == null) return false;
    return await (_db.update(_db.listEntries)..where(
              (row) => row.id.equals(entryId) & row.listId.equals(listId),
            ))
            .write(
              ListEntriesCompanion(
                ownedFormat: ownedFormat,
                isGhost: isGhost,
                condition: condition,
                notes: notes,
                lookingFor: lookingFor,
              ),
            ) ==
        1;
  });

  Future<int> removeEntries({
    required int? userId,
    required int listId,
    required Set<int> entryIds,
  }) => _db.transaction(() async {
    if (entryIds.isEmpty || await _ownedList(userId, listId) == null) return 0;
    return (_db.delete(
      _db.listEntries,
    )..where((row) => row.listId.equals(listId) & row.id.isIn(entryIds))).go();
  });
}
