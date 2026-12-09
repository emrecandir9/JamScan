import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/data/history_repository.dart';
import 'package:jamscan/data/local/app_database.dart' show AppDatabase;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/history.dart';
import 'package:jamscan/screens/history/history_sheet.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/history_store.dart';

import '../support/test_app.dart';

class _Repository extends HistoryRepository {
  _Repository(super.db);
  List<HistoryItem> rows = [
    HistoryItem(
      id: '1',
      kind: HistoryKind.scan,
      createdAt: DateTime.now(),
      album: MockCatalog.rumours,
    ),
    HistoryItem(
      id: '2',
      kind: HistoryKind.search,
      createdAt: DateTime.now(),
      album: MockCatalog.blueTrain,
      query: 'blue',
    ),
  ];
  Completer<void>? readGate;
  Completer<void>? clearGate;
  bool failRead = false;
  bool failDelete = false;
  @override
  Future<List<HistoryItem>> load(int? userId) async {
    await readGate?.future;
    if (failRead) throw StateError('Test read failure');
    return List.of(rows);
  }

  @override
  Future<int> clear({
    required int? userId,
    required bool Function() isCurrent,
  }) async {
    await clearGate?.future;
    if (!isCurrent()) throw HistoryCancelled();
    if (failDelete) throw StateError('Test delete failure');
    final count = rows.length;
    rows.clear();
    return count;
  }

  @override
  Future<int> remove({
    required int? userId,
    required int entryId,
    required bool Function() isCurrent,
  }) async {
    if (failDelete) throw StateError('Test delete failure');
    rows.removeWhere((row) => row.id == '$entryId');
    return 1;
  }
}

void main() {
  late AppDatabase db;
  late AuthController auth;
  late HistoryStore history;
  late _Repository repository;
  late AppDependencies deps;
  void setup() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    auth = AuthController.mock(signedInAsDemo: true);
    repository = _Repository(db);
    history = HistoryStore.persistent(auth, repository);
    deps = testDependencies(auth: auth, history: history);
  }

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      AppScope(
        dependencies: deps,
        child: const MaterialApp(home: Scaffold(body: HistorySheet())),
      ),
    );
  }

  Future<void> cleanup(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    deps.dispose();
    await tester.pump();
    await tester.runAsync(db.close);
  }

  testWidgets(
    'loading is distinct from empty and stored history can be filtered',
    (tester) async {
      setup();
      repository.readGate = Completer<void>();
      await pump(tester);
      expect(find.byKey(const Key('history.loading')), findsOneWidget);
      expect(find.text('Nothing here yet'), findsNothing);
      repository.readGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text(MockCatalog.rumours.title), findsOneWidget);
      await tester.tap(find.text('Searches'));
      await tester.pumpAndSettle();
      expect(find.text(MockCatalog.rumours.title), findsNothing);
      expect(find.text(MockCatalog.blueTrain.title), findsOneWidget);
      await cleanup(tester);
    },
  );

  testWidgets('clear keeps rows visible until the write completes', (
    tester,
  ) async {
    setup();
    await pump(tester);
    await tester.pumpAndSettle();
    repository.clearGate = Completer<void>();
    await tester.tap(find.text('Clear all'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(find.text(MockCatalog.rumours.title), findsOneWidget);
    repository.clearGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Nothing here yet'), findsOneWidget);
    await cleanup(tester);
  });

  testWidgets('delete failure is reported without removing the row', (
    tester,
  ) async {
    setup();
    await pump(tester);
    await tester.pumpAndSettle();
    repository.failDelete = true;
    await tester.tap(find.byTooltip('Remove from history').first);
    await tester.pumpAndSettle();
    expect(find.text(MockCatalog.rumours.title), findsOneWidget);
    expect(
      find.text(
        'Could not update your history. Please reopen it and try again.',
      ),
      findsOneWidget,
    );
    repository.failDelete = false;
    await tester.tap(find.byTooltip('Remove from history').first);
    await tester.pumpAndSettle();
    expect(find.text(MockCatalog.rumours.title), findsNothing);
    await cleanup(tester);
  });

  testWidgets(
    'load error offers retry and does not masquerade as empty history',
    (tester) async {
      setup();
      repository.failRead = true;
      await pump(tester);
      await tester.pumpAndSettle();
      expect(
        find.text('Could not load your history. Please try again.'),
        findsOneWidget,
      );
      expect(find.text('Nothing here yet'), findsNothing);
      repository.failRead = false;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text(MockCatalog.rumours.title), findsOneWidget);
      await cleanup(tester);
    },
  );

  testWidgets(
    'logout removes the previous profile history from an open sheet',
    (tester) async {
      setup();
      await pump(tester);
      await tester.pumpAndSettle();
      await auth.signOut();
      await tester.pumpAndSettle();
      expect(find.text(MockCatalog.rumours.title), findsNothing);
      expect(find.text(MockCatalog.blueTrain.title), findsNothing);
      await cleanup(tester);
    },
  );
}
