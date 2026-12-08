import 'package:drift/drift.dart';

import '../../models/album.dart' as model;
import 'app_database.dart';

/// Reuses a release row without replacing richer cached metadata.
/// Shared catalogue metadata has no profile-owned notes or history.
class SavedAlbumWriter {
  SavedAlbumWriter(this.db);
  final AppDatabase db;
  Future<int> save(model.Album album) => db.transaction(() async {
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
        metadataSource: const Value('local'),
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
  });
}
