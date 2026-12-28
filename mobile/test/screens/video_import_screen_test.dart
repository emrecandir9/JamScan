import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/services/frame_scan_api.dart';
import 'package:jamscan/services/gallery_import_service.dart';

import '../support/fake_video_frames.dart';
import '../support/test_app.dart';

/// Rumours is in the demo's first collection (My Vinyl); Discovery and
/// Live at the Garage are not.
Map<int, List<ScanCover>> get _shelf => {
  0: [geometryCover(MockCatalog.rumours.id)],
  500: [geometryCover(MockCatalog.discovery.id)],
  1000: [geometryCover(MockCatalog.liveAtTheGarage.id)],
};

Future<AppDependencies> _openImport(
  WidgetTester tester, {
  Map<int, List<ScanCover>>? byWindow,
  Duration length = const Duration(seconds: 2),
  FakeCamera? camera,
}) async {
  final gallery = FakeGallery()
    ..videoResult = GalleryImportResult(
      GalleryImportStatus.selected,
      image: XFile('/nonexistent/shelf.mov'),
    );
  final deps = await pumpApp(
    tester,
    dependencies: testDependencies(
      signedIn: true,
      gallery: gallery,
      camera: camera,
      videoFrames: FakeVideoFrames(length: length),
      frameScan: ScriptedScanApi(byWindow: byWindow ?? _shelf),
    ),
  );
  await tapKey(tester, 'capture.gallery');
  await tapKey(tester, 'gallery.video');
  await tester.pumpAndSettle();
  return deps;
}

Finder _row(Album album) => find.byKey(Key('videoImport.row.${album.id}'));

bool _ticked(WidgetTester tester, Album album) {
  final box = tester.widget<Checkbox>(
    find.descendant(of: _row(album), matching: find.byType(Checkbox)),
  );
  return box.value ?? false;
}

Future<void> _pickTarget(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(const Key('videoImport.target')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(name).last);
  await tester.pumpAndSettle();
}

String _buttonLabel(WidgetTester tester) {
  final button = find.byKey(const Key('videoImport.add'));
  return tester
      .widget<Text>(find.descendant(of: button, matching: find.byType(Text)))
      .data!;
}

void main() {
  testWidgets('lists found records, addable ones ticked, button says Add all', (
    tester,
  ) async {
    await _openImport(tester);

    expect(find.text('3 records found'), findsOneWidget);
    expect(_ticked(tester, MockCatalog.discovery), isTrue);
    expect(_ticked(tester, MockCatalog.liveAtTheGarage), isTrue);
    expect(_ticked(tester, MockCatalog.rumours), isFalse);
    expect(find.text('Already in My Vinyl'), findsOneWidget);
    expect(_buttonLabel(tester), 'Add all');
    expect(
      find.text(
        "Don't see a record? It may not be in our database yet, "
        'or it went by too fast.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('unticking one changes the button; Select all restores', (
    tester,
  ) async {
    await _openImport(tester);

    await tester.tap(_row(MockCatalog.discovery));
    await tester.pumpAndSettle();
    expect(_buttonLabel(tester), 'Add 1 selected');

    await tapKey(tester, 'videoImport.selectAll');
    expect(_buttonLabel(tester), 'Add all');
    expect(find.text('Clear'), findsOneWidget);

    await tapKey(tester, 'videoImport.selectAll');
    expect(_buttonLabel(tester), 'Add selected');
  });

  testWidgets('switching collection updates already-in rows', (tester) async {
    await _openImport(tester);
    await tester.tap(_row(MockCatalog.discovery));
    await tester.pumpAndSettle();

    await _pickTarget(tester, 'Jazz Shelf');

    expect(find.text('Already in My Vinyl'), findsNothing);
    expect(_ticked(tester, MockCatalog.rumours), isTrue);
    expect(_ticked(tester, MockCatalog.discovery), isFalse);
    expect(_buttonLabel(tester), 'Add 2 selected');
  });

  testWidgets('Add puts ticked records in the collection as vinyl', (
    tester,
  ) async {
    final deps = await _openImport(tester);

    await tapKey(tester, 'videoImport.add');

    expect(
      find.text('Added 2 records to My Vinyl · 1 was already there'),
      findsOneWidget,
    );
    final myVinyl = deps.library.listsOf(ListKind.collection).first;
    final entry = myVinyl.entries.firstWhere(
      (e) => e.album.id == MockCatalog.discovery.id,
    );
    expect(entry.format, MediaFormat.vinyl);
    expect(entry.isGhost, isFalse);
    expect(find.byKey(const Key('videoImport.screen')), findsNothing);
  });

  testWidgets('a record wanted in the collection is ticked and becomes owned', (
    tester,
  ) async {
    final deps = await _openImport(tester);
    final myVinyl = deps.library.listsOf(ListKind.collection).first;
    await deps.library.addAlbum(
      listId: myVinyl.id,
      album: MockCatalog.liveAtTheGarage,
      ghost: true,
    );
    await tester.pumpAndSettle();

    expect(_ticked(tester, MockCatalog.liveAtTheGarage), isTrue);
    expect(find.text('Already in My Vinyl'), findsOneWidget);

    await tapKey(tester, 'videoImport.add');

    expect(
      find.text('Added 2 records to My Vinyl · 1 was already there'),
      findsOneWidget,
    );
    final entry = deps.library
        .listById(myVinyl.id)!
        .entries
        .firstWhere((e) => e.album.id == MockCatalog.liveAtTheGarage.id);
    expect(entry.isGhost, isFalse);
    expect(entry.format, MediaFormat.vinyl);
  });

  testWidgets('New collection in the picker creates one and adds there', (
    tester,
  ) async {
    final deps = await _openImport(tester);
    final before = deps.library.listsOf(ListKind.collection).length;

    await _pickTarget(tester, 'New collection…');
    await tester.enterText(find.byKey(const Key('listName.field')), 'Garage');
    await tapKey(tester, 'listName.confirm');

    final collections = deps.library.listsOf(ListKind.collection);
    expect(collections, hasLength(before + 1));
    expect(find.text('Garage'), findsOneWidget);
    expect(_ticked(tester, MockCatalog.rumours), isTrue);
    expect(_buttonLabel(tester), 'Add all');

    await tapKey(tester, 'videoImport.add');
    final garage = collections.firstWhere((l) => l.name == 'Garage');
    expect(deps.library.listById(garage.id)!.entries, hasLength(3));
  });

  testWidgets('cancel asks to review or discard', (tester) async {
    final gallery = FakeGallery()
      ..videoResult = GalleryImportResult(
        GalleryImportStatus.selected,
        image: XFile('/nonexistent/shelf.mov'),
      );
    await pumpApp(
      tester,
      dependencies: testDependencies(
        signedIn: true,
        gallery: gallery,
        videoFrames: FakeVideoFrames(length: const Duration(seconds: 30)),
        frameScan: ScriptedScanApi(
          byWindow: _shelf,
          delay: const Duration(milliseconds: 200),
        ),
      ),
    );
    await tapKey(tester, 'capture.gallery');
    await tapKey(tester, 'gallery.video');
    await tester.pump(const Duration(seconds: 2));

    expect(find.textContaining('Looking for records'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(find.textContaining('Stop and review the'), findsOneWidget);

    await tester.tap(find.text('Review'));
    await tester.pumpAndSettle();
    expect(find.textContaining('records found'), findsOneWidget);
  });

  testWidgets('too long video shows the trim message', (tester) async {
    await _openImport(tester, length: const Duration(minutes: 3));
    expect(
      find.text(
        'This video is longer than 2 minutes. '
        'Trim it or film your shelf in parts.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('no records shows the empty state', (tester) async {
    await _openImport(tester, byWindow: const {});
    expect(find.text('No records found'), findsOneWidget);
    expect(find.text('Try filming closer and slower.'), findsOneWidget);
    expect(find.text('Search'), findsOneWidget);
  });

  testWidgets('Search adds the picked album ticked', (tester) async {
    await _openImport(tester, byWindow: const {});

    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('search.field')), 'discovery');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discovery').first);
    await tester.pumpAndSettle();

    expect(find.text('1 record found'), findsOneWidget);
    expect(_ticked(tester, MockCatalog.discovery), isTrue);
  });

  testWidgets('What we saw opens the frame strip', (tester) async {
    await _openImport(tester);

    await tapKey(tester, 'videoImport.whatWeSaw');

    expect(
      find.text('Tap a record without an outline to identify it.'),
      findsOneWidget,
    );
  });
}
