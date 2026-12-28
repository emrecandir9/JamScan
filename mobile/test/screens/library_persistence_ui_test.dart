import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/data/library_repository.dart';
import 'package:jamscan/data/local/app_database.dart' show AppDatabase;
import 'package:jamscan/models/library.dart';
import 'package:jamscan/screens/library/list_dialogs.dart';
import 'package:jamscan/screens/library/library_screen.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/library_draft.dart';
import 'package:jamscan/state/library_store.dart';

import '../support/test_app.dart';

class _Repository extends LibraryRepository {
  _Repository(super.db);
  List<AlbumList> saved = [];
  Completer<void>? writeGate;
  bool fail = false;
  @override
  Future<List<AlbumList>> load(int userId) async => saved;
  @override
  Future<T> mutate<T>(
    int userId,
    T Function(LibraryDraft) edit, {
    required bool Function() isCurrent,
  }) async {
    await writeGate?.future;
    if (fail || !isCurrent()) throw StateError('Test failure');
    final draft = LibraryDraft(saved);
    final result = edit(draft);
    saved = draft.lists;
    return result;
  }
}

void main() {
  late AppDatabase db;
  late AuthController auth;
  late _Repository repository;
  late LibraryStore store;
  late AppDependencies deps;
  void setup() {
    db = AppDatabase.withExecutor(NativeDatabase.memory());
    auth = AuthController.mock(signedInAsDemo: true);
    repository = _Repository(db);
    store = LibraryStore.persistent(auth, repository);
    deps = testDependencies(auth: auth, library: store);
  }

  Future<void> cleanup(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    deps.dispose();
    await tester.pump();
    await tester.runAsync(db.close);
  }

  Future<void> openDialog(WidgetTester tester) async {
    await tester.pumpWidget(
      AppScope(
        dependencies: deps,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showListNameDialog(context),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('listName.field')), 'Shelf');
    await tester.pump();
  }

  testWidgets('create dialog waits for persistence before closing', (
    tester,
  ) async {
    setup();
    await openDialog(tester);
    repository.writeGate = Completer<void>();
    await tester.tap(find.byKey(const Key('listName.confirm')));
    await tester.pump();
    expect(find.byKey(const Key('listName.field')), findsOneWidget);
    expect(store.listsOf(ListKind.collection), isEmpty);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('listName.confirm')))
          .onPressed,
      isNull,
    );
    repository.writeGate!.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('listName.field')), findsNothing);
    expect(store.listsOf(ListKind.collection).single.name, 'Shelf');
    await cleanup(tester);
  });

  testWidgets('failed save stays open, shows an error and allows retry', (
    tester,
  ) async {
    setup();
    repository.fail = true;
    await openDialog(tester);
    await tester.tap(find.byKey(const Key('listName.confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('listName.field')), findsOneWidget);
    expect(
      find.text('Could not update your library. Reopen it and try again.'),
      findsOneWidget,
    );
    expect(store.lists, isEmpty);
    repository.fail = false;
    await tester.tap(find.byKey(const Key('listName.confirm')));
    await tester.pumpAndSettle();
    expect(store.listsOf(ListKind.collection).single.name, 'Shelf');
    await cleanup(tester);
  });

  testWidgets('logout dismisses an open library dialog', (tester) async {
    setup();
    await openDialog(tester);
    await auth.signOut();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('listName.field')), findsNothing);
    expect(store.lists, isEmpty);
    await cleanup(tester);
  });

  testWidgets('logout removes saved lists from the library screen', (
    tester,
  ) async {
    setup();
    final creating = store.createList('Private shelf', ListKind.collection);
    await tester.pump();
    await creating;
    await tester.pumpWidget(
      AppScope(
        dependencies: deps,
        child: const MaterialApp(home: LibraryScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Private shelf'), findsOneWidget);
    await auth.signOut();
    await tester.pumpAndSettle();
    expect(find.text('Private shelf'), findsNothing);
    expect(find.text('Sign in to build your library'), findsOneWidget);
    await cleanup(tester);
  });
}
