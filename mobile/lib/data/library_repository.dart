import 'package:drift/drift.dart';

import '../models/album.dart' as model;
import '../models/library.dart' as model;
import '../state/library_draft.dart';
import 'local/album_mapping.dart';
import 'local/app_database.dart';
import 'local/daos/profile_library_dao.dart';
import 'local/tables.dart';

/// Shared release metadata is separate from profile-owned lists and entries.
class LibraryRepository {
  LibraryRepository(this.db) : scoped = ProfileLibraryDao(db);
  final AppDatabase db;
  final ProfileLibraryDao scoped;

  Future<List<model.AlbumList>> load(int userId) => db.transaction(() async {
    final result = <model.AlbumList>[];
    final albums = <int, model.Album>{};
    for (final list in await scoped.listsFor(userId)) {
      final entries = <model.ListEntry>[];
      for (final row in await scoped.entriesForList(
        userId: userId,
        listId: list.id,
      )) {
        var album = albums[row.album.id];
        if (album == null) {
          final stored = await db.albumDao.getAlbumWithTracks(row.album.id);
          if (stored == null) continue;
          album = stored.toViewModel();
          albums[row.album.id] = album;
        }
        final entry = row.entry;
        entries.add(
          model.ListEntry(
            id: '${entry.id}',
            album: album,
            addedAt: entry.addedAt,
            format: model.MediaFormat.values
                .where((f) => f.name == entry.ownedFormat)
                .firstOrNull,
            condition: entry.condition,
            notes: entry.notes ?? '',
            isGhost: entry.isGhost,
            lookingFor: entry.lookingFor,
          ),
        );
      }
      result.add(
        model.AlbumList(
          id: '${list.id}',
          name: list.name,
          kind: model.ListKind.values.byName(list.type.name),
          entries: List.unmodifiable(entries),
        ),
      );
    }
    return result;
  });

  /// Read, edit and persist together, so moves and bulk saves are atomic.
  /// Only changed rows are written. Existing row IDs and metadata are retained.
  Future<T> mutate<T>(
    int userId,
    T Function(LibraryDraft) edit, {
    required bool Function() isCurrent,
  }) => db.transaction(() async {
    final before = await load(userId);
    if (!isCurrent()) throw StateError('Profile changed');
    final draft = LibraryDraft(before);
    final value = edit(draft);
    final ids = <String, String>{};
    final previous = {for (final list in before) list.id: list};
    for (final old in before) {
      if (draft.listById(old.id) == null) {
        await scoped.deleteList(userId: userId, listId: int.parse(old.id));
      }
    }
    for (final list in draft.lists) {
      final old = previous[list.id];
      if (identical(old, list)) continue;
      final int listId;
      if (old == null) {
        listId = (await scoped.createList(
          userId: userId,
          name: list.name,
          type: ListType.values.byName(list.kind.name),
        ))!;
        ids[list.id] = '$listId';
      } else {
        listId = int.parse(list.id);
        if (old.name != list.name) {
          await scoped.renameList(
            userId: userId,
            listId: listId,
            name: list.name,
          );
        }
      }
      final oldEntries = {
        for (final e in old?.entries ?? <model.ListEntry>[]) e.id: e,
      };
      final kept = list.entries.map((e) => e.id).toSet();
      await scoped.removeEntries(
        userId: userId,
        listId: listId,
        entryIds: oldEntries.keys
            .where((id) => !kept.contains(id))
            .map(int.parse)
            .toSet(),
      );
      for (final entry in list.entries) {
        if (identical(oldEntries[entry.id], entry)) continue;
        if (!oldEntries.containsKey(entry.id)) {
          final albumId = await _saveRelease(entry.album);
          final id = await scoped.saveAlbum(
            userId: userId,
            listId: listId,
            albumId: albumId,
            ownedFormat: entry.format?.name,
            isGhost: entry.isGhost,
            condition: entry.condition,
            notes: entry.notes,
            lookingFor: entry.lookingFor,
          );
          if (id == null) throw StateError('List unavailable');
          await (db.update(db.listEntries)..where((row) => row.id.equals(id)))
              .write(ListEntriesCompanion(addedAt: Value(entry.addedAt)));
        } else {
          await scoped.updateEntry(
            userId: userId,
            listId: listId,
            entryId: int.parse(entry.id),
            ownedFormat: Value(entry.format?.name),
            isGhost: Value(entry.isGhost),
            condition: Value(entry.condition),
            notes: Value(entry.notes),
            lookingFor: Value(entry.lookingFor),
          );
        }
      }
    }
    // Cancel and roll back if logout/profile switching happened during a write.
    if (!isCurrent()) throw StateError('Profile changed');
    return value is String ? (ids[value] ?? value) as T : value;
  });

  Future<int> _saveRelease(model.Album album) async {
    // Do not replace richer cached metadata with a partial recognition result.
    final existing = await db.albumDao.findByReleaseId(album.id);
    if (existing != null) return existing.id;
    if (album.id.startsWith('local-')) {
      final id = int.tryParse(album.id.substring(6));
      if (id != null && await db.albumDao.getAlbumWithTracks(id) != null) {
        return id;
      }
    }
    return db.albumDao.saveAlbumWithTracks(
      album: AlbumsCompanion.insert(
        releaseId: Value(album.id),
        artist: album.artist,
        title: album.title,
        year: Value(album.year == 0 ? null : album.year),
        coverUrl: Value(album.coverUrl),
        discogsFormat: Value(
          album.pressingFormat.isEmpty
              ? album.format.label
              : album.pressingFormat,
        ),
        label: Value(album.label),
        catalogNumber: Value(album.catalogNumber),
        genres: Value(album.genres),
        rating: Value(album.rating),
        metadataSource: const Value('local-library'),
      ),
      tracklist: [
        for (final (index, track) in album.tracks.indexed)
          TracksCompanion(
            albumId: const Value(0),
            position: Value(index + 1),
            positionLabel: Value(track.position),
            title: Value(track.title),
            durationSeconds: Value(track.duration.inSeconds),
            popularityRank: Value(track.popularityRank),
            previewUrl: Value(track.hasPreview ? track.previewUrl : null),
          ),
      ],
    );
  }
}
