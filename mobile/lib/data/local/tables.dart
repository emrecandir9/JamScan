import 'dart:convert';

import 'package:drift/drift.dart';

/// Kind of list a user keeps. Stored as text, as in the ER diagram.
enum ListType { collection, wishlist }

/// How a history entry was created. Stored as text, as in the ER diagram.
enum HistoryKind { scan, manualSearch }

/// Stores a list of strings (genres, styles) as a JSON array in one column.
///
/// Genres and styles are only ever read together with their album, so a
/// separate table would add joins without a query that needs it.
class StringListConverter extends TypeConverter<List<String>, String> {
  const StringListConverter();

  @override
  List<String> fromSql(String fromDb) {
    try {
      final decoded = jsonDecode(fromDb);
      if (decoded is List) {
        return decoded.whereType<String>().toList();
      }
    } on FormatException {
      // Fall through: a corrupt value reads as an empty list.
    }
    return const [];
  }

  @override
  String toSql(List<String> value) => jsonEncode(value);
}

/// Application user. Local-only for now; authentication is a later story.
class Users extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get displayName => text().withLength(min: 1, max: 100)();
  TextColumn get email => text().unique()();
  TextColumn get passwordHash => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// A collection or wishlist belonging to a user.
@DataClassName('AlbumList')
class Lists extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();
  TextColumn get name => text().withLength(min: 1, max: 100)();
  TextColumn get type => textEnum<ListType>()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// A recognised release. [releaseId] is the external Discogs identifier;
/// the primary key is a synthetic integer (decision 1 in DATA_MODEL.md).
class Albums extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get releaseId => text().nullable().unique()();
  TextColumn get artist => text()();
  TextColumn get title => text()();
  IntColumn get year => integer().nullable()();
  TextColumn get coverPath => text().nullable()();
  TextColumn get discogsFormat => text().nullable()();
  TextColumn get metadataSource =>
      text().withDefault(const Constant('manual'))();

  /// When the metadata was last fetched; used for cache freshness (S2-05).
  DateTimeColumn get fetchedAt => dateTime().withDefault(currentDateAndTime)();

  // Extended Discogs metadata, added in schema version 2 (S2-05).

  /// Remote cover image URL from Discogs. [coverPath] is the local copy.
  TextColumn get coverUrl => text().nullable()();
  TextColumn get label => text().nullable()();
  TextColumn get catalogNumber => text().nullable()();
  TextColumn get genres => text()
      .map(const StringListConverter())
      .withDefault(const Constant('[]'))();
  TextColumn get styles => text()
      .map(const StringListConverter())
      .withDefault(const Constant('[]'))();

  /// Discogs community rating out of 5, or null when nobody rated it.
  RealColumn get rating => real().nullable()();

  /// Preview lookup result from the backend: `available`, `partial`,
  /// `none_found` or `service_unavailable`.
  TextColumn get previewStatus => text().nullable()();
}

/// One track of an album's tracklist.
class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get albumId =>
      integer().references(Albums, #id, onDelete: KeyAction.cascade)();
  IntColumn get position => integer()();
  TextColumn get title => text()();
  IntColumn get popularityRank => integer().nullable()();
  TextColumn get previewUrl => text().nullable()();
  TextColumn get previewSource => text().nullable()();

  /// Position as printed on the release, for example `A1` (schema v2).
  TextColumn get positionLabel => text().nullable()();

  /// Track length in seconds, or null when Discogs has none (schema v2).
  IntColumn get durationSeconds => integer().nullable()();

  /// A tracklist cannot contain the same position twice.
  @override
  List<Set<Column>> get uniqueKeys => [
    {albumId, position},
  ];
}

/// An album saved into a list, with the user's own ownership details.
class ListEntries extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get listId =>
      integer().references(Lists, #id, onDelete: KeyAction.cascade)();
  IntColumn get albumId =>
      integer().references(Albums, #id, onDelete: KeyAction.cascade)();
  TextColumn get ownedFormat => text().nullable()();
  TextColumn get condition => text().nullable()();
  TextColumn get notes => text().nullable()();
  BoolColumn get isGhost => boolean().withDefault(const Constant(false))();
  TextColumn get lookingFor => text().withDefault(const Constant(''))();
  IntColumn get priority => integer().nullable()();
  DateTimeColumn get addedAt => dateTime().withDefault(currentDateAndTime)();

  /// Duplicate rule (decision 2 in DATA_MODEL.md): the same album cannot be
  /// added to the same list twice.
  @override
  List<Set<Column>> get uniqueKeys => [
    {listId, albumId},
  ];
}

/// A scan or manual search performed by a user.
class HistoryEntries extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get userId =>
      integer().references(Users, #id, onDelete: KeyAction.cascade)();
  IntColumn get albumId => integer().nullable().references(
    Albums,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get kind => textEnum<HistoryKind>()();
  TextColumn get queryText => text().nullable()();
  BoolColumn get afterFailedScan =>
      boolean().withDefault(const Constant(false))();
  TextColumn get imagePath => text().nullable()();
  RealColumn get confidence => real().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// Local login sessions. Raw tokens live only in secure storage.
class LocalSessions extends Table {
  TextColumn get tokenHash => text()();

  IntColumn get userId =>
      integer().unique().references(Users, #id, onDelete: KeyAction.cascade)();

  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {tokenHash};
}
