import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables.dart';

part 'session_dao.g.dart';

@DriftAccessor(tables: [LocalSessions, Users])
class SessionDao extends DatabaseAccessor<AppDatabase> with _$SessionDaoMixin {
  SessionDao(super.db);

  /// Replaces the installation's active session atomically.
  /// Accepts only a token digest, never the raw token.
  Future<void> replaceSession({
    required int userId,
    required String tokenHash,
  }) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(tokenHash)) {
      throw ArgumentError(
        'Session token digest must be a lowercase SHA-256 hex string',
      );
    }

    return transaction(() async {
      await delete(localSessions).go();
      await into(localSessions).insert(
        LocalSessionsCompanion.insert(tokenHash: tokenHash, userId: userId),
      );
    });
  }

  /// Resolves a session only while its profile still exists.
  Future<User?> findUserForTokenHash(String tokenHash) async {
    final query = select(users).join([
      innerJoin(localSessions, localSessions.userId.equalsExp(users.id)),
    ])..where(localSessions.tokenHash.equals(tokenHash));

    final row = await query.getSingleOrNull();
    return row?.readTable(users);
  }

  /// Revokes exactly this token, leaving a newer session untouched.
  Future<int> revokeTokenHash(String tokenHash) {
    return (delete(
      localSessions,
    )..where((session) => session.tokenHash.equals(tokenHash))).go();
  }

  /// Revokes all local sessions without deleting profiles or saved data.
  Future<int> revokeAll() {
    return delete(localSessions).go();
  }
}
