import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:jamscan/mock/mock_catalog.dart';
import 'package:jamscan/models/album.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/screens/scan/scan_flow_screen.dart';
import 'package:jamscan/services/recognition_service.dart';
import 'package:jamscan/state/library_store.dart';
import 'package:jamscan/state/recognition_session.dart';
import 'package:jamscan/vision/frame_scanner.dart';
import 'package:jamscan/widgets/album_art.dart';
import 'package:jamscan/widgets/taskbars.dart';

import '../support/fake_live_scanner.dart';
import '../support/fake_preview_audio.dart';
import '../support/fake_recognition_api.dart';
import '../support/test_app.dart';

/// S3-01: design and user-friendliness changes from the 06/12/2026 test.
void main() {
  Future<void> pressBack(WidgetTester tester) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/navigation',
      const JSONMethodCodec().encodeMethodCall(const MethodCall('popRoute')),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  group('library', () {
    testWidgets('a ghost shows its cover, faded', (tester) async {
      const album = Album(
        id: 'ghost-1',
        title: 'Blue Train',
        artist: 'John Coltrane',
        year: 1957,
        format: MediaFormat.vinyl,
        formatDescription: 'Vinyl LP',
        pressingFormat: 'Vinyl, LP',
        label: 'Blue Note',
        catalogNumber: 'BLP 1577',
        country: 'US',
        genres: ['Jazz'],
        tracks: [],
        coverUrl: 'https://example.com/blue-train.jpg',
      );
      await tester.pumpWidget(
        const MaterialApp(home: AlbumArt(album: album, ghost: true)),
      );

      final faded = tester.widget<Opacity>(
        find.byKey(const Key('albumArt.ghostCover')),
      );
      expect(faded.opacity, lessThan(0.5));
      expect(find.bySemanticsLabel('Ghost: Blue Train'), findsOneWidget);
    });

    testWidgets('a ghost without a cover keeps the record icon', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: AlbumArt(album: MockCatalog.kindOfBlue, ghost: true),
        ),
      );
      expect(find.byKey(const Key('albumArt.ghostCover')), findsNothing);
      expect(find.byIcon(Icons.album_outlined), findsOneWidget);
    });

    testWidgets('an empty list shows one "Empty" tile', (tester) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await deps.library.createList('Shop finds', ListKind.collection);
      await tapKey(tester, 'taskbar.library');

      expect(find.byKey(const Key('listCard.empty')), findsOneWidget);
      expect(find.text('Empty'), findsOneWidget);
    });
  });

  group('one wishlist', () {
    testWidgets('every account has exactly one wishlist', (tester) async {
      final deps = await pumpApp(tester);
      await deps.auth.register(
        displayName: 'New Person',
        email: 'new@example.com',
        password: 'secret12',
      );
      await tester.pumpAndSettle();

      final library = deps.library;
      expect(library.listsOf(ListKind.wishlist), hasLength(1));
      final wishlist = library.wishlist!;
      expect(wishlist.name, 'Wishlist');

      // No second wishlist, and it cannot be deleted.
      expect(await library.createList('More', ListKind.wishlist), wishlist.id);
      await expectLater(
        library.deleteList(wishlist.id),
        throwsA(isA<LibraryFailure>()),
      );
      expect(library.listsOf(ListKind.wishlist), hasLength(1));
    });

    testWidgets('the new-list dialog only creates collections', (tester) async {
      await pumpApp(tester, dependencies: testDependencies(signedIn: true));
      await tapKey(tester, 'taskbar.library');
      await tester.tap(find.byTooltip('New collection'));
      await tester.pumpAndSettle();

      expect(find.text('New collection'), findsOneWidget);
      expect(find.byType(ChoiceChip), findsNothing);
    });

    testWidgets('the wishlist has no delete option', (tester) async {
      await pumpApp(tester, dependencies: testDependencies(signedIn: true));
      await tapKey(tester, 'taskbar.library');

      await tester.longPress(find.text('2 albums'));
      await tester.pumpAndSettle();
      expect(find.text('Rename list'), findsOneWidget);
      expect(find.text('Delete list'), findsNothing);
    });

    testWidgets('the heart toggles the album in the wishlist', (tester) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(signedIn: true),
      );
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await tester.tap(find.byTooltip('Add to wishlist'));
      await tester.pump();

      expect(find.text('Save album'), findsNothing);
      expect(
        deps.library.wishlist!.containsAlbum(MockCatalog.rumours.id),
        isTrue,
      );
      expect(find.text('Saved to Wishlist'), findsOneWidget);
      // The heart is filled while the album is in the wishlist.
      expect(
        find.descendant(
          of: find.byKey(const Key('scan.wishlist')),
          matching: find.byIcon(Icons.favorite),
        ),
        findsOneWidget,
      );

      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Remove from wishlist'));
      await tester.pump();
      expect(find.text('Removed from Wishlist'), findsOneWidget);
      expect(
        deps.library.wishlist!.containsAlbum(MockCatalog.rumours.id),
        isFalse,
      );
      expect(find.byTooltip('Add to wishlist'), findsOneWidget);

      // Undo puts it back.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('UNDO').hitTestable());
      await tester.pumpAndSettle();
      expect(
        deps.library.wishlist!.containsAlbum(MockCatalog.rumours.id),
        isTrue,
      );
    });

    testWidgets('the save message goes away after 2 seconds', (tester) async {
      await pumpApp(tester, dependencies: testDependencies(signedIn: true));
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await tester.tap(find.byTooltip('Add to wishlist'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Saved to Wishlist'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 2500));
      await tester.pumpAndSettle();
      expect(find.text('Saved to Wishlist'), findsNothing);
    });
  });

  group('result card', () {
    testWidgets('keeps title, artist, save buttons and a preview', (
      tester,
    ) async {
      await pumpApp(
        tester,
        dependencies: testDependencies(catalog: PreviewCatalog()),
      );
      await showResultViaSearch(tester, query: 'test', title: 'Test album');

      expect(inResultCard('Test album'), findsOneWidget);
      expect(inResultCard('Test artist · 2026 · Vinyl LP'), findsOneWidget);
      expect(find.byTooltip('Add to collection'), findsOneWidget);
      expect(find.byTooltip('Add to wishlist'), findsOneWidget);
      expect(find.byTooltip('Play preview'), findsOneWidget);
      expect(inResultCard('Learn more'), findsOneWidget);
      expect(find.text('Stop preview'), findsNothing);
      expect(find.text('Tap shutter to scan next'), findsNothing);
    });

    testWidgets('closes with the X button', (tester) async {
      await pumpApp(tester);
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await tapKey(tester, 'scan.closeResult');
      expect(find.byKey(const Key('scan.resultCard')), findsNothing);
    });

    testWidgets('closes when swiped down', (tester) async {
      await pumpApp(tester);
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await tester.drag(
        find.byKey(const Key('scan.resultCard')),
        const Offset(0, 160),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scan.resultCard')), findsNothing);
    });

    testWidgets('a short drag does not close it', (tester) async {
      await pumpApp(tester);
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await tester.timedDrag(
        find.byKey(const Key('scan.resultCard')),
        const Offset(0, 30),
        const Duration(milliseconds: 500),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scan.resultCard')), findsOneWidget);
    });

    testWidgets('the back button closes it before leaving', (tester) async {
      await pumpApp(tester);
      await showResultViaSearch(tester, query: 'rumours', title: 'Rumours');

      await pressBack(tester);
      expect(find.byKey(const Key('scan.resultCard')), findsNothing);
      expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
    });
  });

  group('photo mode', () {
    LiveMatch found(String releaseId) => LiveMatch(
      candidate(releaseId),
      img.encodeJpg(img.Image(width: 16, height: 16)),
    );

    testWidgets('is the default, with live analysis off', (tester) async {
      final live = FakeLiveScanner();
      await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

      expect(live.analysisPaused, isTrue);
      await tapKey(tester, 'scan.mode.live');
      expect(live.analysisPaused, isFalse);
      await tapKey(tester, 'scan.mode.photo');
      expect(live.analysisPaused, isTrue);
    });

    testWidgets('live matches are ignored in photo mode', (tester) async {
      final live = FakeLiveScanner();
      final session = RecognitionSession(api: FakeRecognitionApi());
      await pumpApp(
        tester,
        dependencies: testDependencies(liveScanner: live, session: session),
      );

      live.matchController.add(found(MockCatalog.rumours.id));
      await tester.pumpAndSettle();
      expect(session.liveJobs, isEmpty);
    });

    testWidgets('a photo is identified without leaving the camera', (
      tester,
    ) async {
      final live = FakeLiveScanner();
      await pumpApp(tester, dependencies: testDependencies(liveScanner: live));

      await tester.tap(find.byKey(const Key('capture.shutter')));
      await tester.pump();
      await tester.pump();

      expect(find.byType(ScanFlowScreen), findsNothing);
      expect(find.text('Identifying photo'), findsOneWidget);

      await tester.pumpAndSettle();
      expect(inResultCard('Kind of Blue'), findsOneWidget);
      expect(find.text('Identifying photo'), findsNothing);
    });

    testWidgets('a photo is recorded only for the account that took it', (
      tester,
    ) async {
      final live = FakeLiveScanner();
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(
          signedIn: true,
          liveScanner: live,
          stepDelay: const Duration(seconds: 1),
        ),
      );

      await tester.tap(find.byKey(const Key('capture.shutter')));
      await tester.pump();
      await tester.pump();
      expect(find.text('Identifying photo'), findsOneWidget);
      // Someone else signs in while the photo is being identified.
      await deps.auth.signOut();
      await deps.auth.register(
        displayName: 'New Person',
        email: 'new@example.com',
        password: 'secret12',
      );
      await tester.pumpAndSettle();

      expect(find.text('Identifying photo'), findsNothing);
      expect(deps.history.items, isEmpty);
    });

    testWidgets('a photo is recorded once in the scan history', (tester) async {
      final deps = await pumpApp(
        tester,
        dependencies: testDependencies(
          signedIn: true,
          liveScanner: FakeLiveScanner(),
        ),
      );
      final before = deps.history.scanCount;

      await tester.tap(find.byKey(const Key('capture.shutter')));
      await tester.pumpAndSettle();

      expect(inResultCard('Kind of Blue'), findsOneWidget);
      expect(deps.history.scanCount, before + 1);
    });

    testWidgets('several photos can be taken while one is identified', (
      tester,
    ) async {
      final live = FakeLiveScanner();
      await pumpApp(
        tester,
        dependencies: testDependencies(
          liveScanner: live,
          stepDelay: const Duration(seconds: 1),
        ),
      );

      await tester.tap(find.byKey(const Key('capture.shutter')));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byKey(const Key('capture.shutter')));
      await tester.pump();
      await tester.pump();

      expect(live.pictureCalls, 2);
      expect(find.text('Identifying photo'), findsNWidgets(2));

      await tester.pumpAndSettle();
      // The first match opens; the second stays in the strip.
      expect(find.byKey(const Key('scan.resultCard')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const Key('scan.liveResults')),
          matching: find.text('Rumours'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('an unsure photo is reviewed from its chip', (tester) async {
      final live = FakeLiveScanner();
      await pumpApp(
        tester,
        dependencies: testDependencies(
          liveScanner: live,
          script: const [RecognitionOutcomeKind.candidates],
        ),
      );

      await tapKey(tester, 'capture.shutter');
      expect(find.byKey(const Key('scan.resultCard')), findsNothing);

      await tester.tap(find.text('Needs review'));
      await tester.pumpAndSettle();
      await tapKey(tester, 'photoReview.candidate.0');

      expect(inResultCard('Kind of Blue'), findsOneWidget);
      expect(find.text('Needs review'), findsNothing);
    });

    testWidgets('an unclear photo can be used anyway', (tester) async {
      final live = FakeLiveScanner();
      await pumpApp(
        tester,
        dependencies: testDependencies(
          liveScanner: live,
          script: const [RecognitionOutcomeKind.tooBlurry],
        ),
      );

      await tapKey(tester, 'capture.shutter');
      await tester.tap(find.text('Unclear photo'));
      await tester.pumpAndSettle();
      await tapKey(tester, 'photoReview.useAnyway');

      expect(inResultCard('Kind of Blue'), findsOneWidget);
    });

    testWidgets('an unrecognised photo leads to manual search', (tester) async {
      final live = FakeLiveScanner();
      await pumpApp(
        tester,
        dependencies: testDependencies(
          liveScanner: live,
          script: const [RecognitionOutcomeKind.notRecognised],
        ),
      );

      await tapKey(tester, 'capture.shutter');
      await tester.tap(find.text('Not identified'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('search.field')), findsOneWidget);
    });
  });

  group('camera page layout', () {
    testWidgets('Profile, shutter, Library below; Photo / Live on the left; '
        'Gallery and Search on the right; History top right', (tester) async {
      await pumpApp(
        tester,
        dependencies: testDependencies(liveScanner: FakeLiveScanner()),
      );

      for (final key in [
        'taskbar.profile',
        'taskbar.library',
        'capture.gallery',
        'capture.shutter',
        'capture.search',
        'scan.history',
        'scan.mode.photo',
      ]) {
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      }
      // The shutter replaces the Scan button in the taskbar.
      expect(find.byKey(const Key('taskbar.scan')), findsNothing);
      final taskbar = tester.getRect(find.byType(ScanTaskbar));
      final shutter = tester.getCenter(
        find.byKey(const Key('capture.shutter')),
      );
      expect(taskbar.contains(shutter), isTrue);
      expect(shutter.dx, closeTo(taskbar.center.dx, 1));

      final profile = tester.getCenter(
        find.byKey(const Key('taskbar.profile')),
      );
      final library = tester.getCenter(
        find.byKey(const Key('taskbar.library')),
      );
      final mode = tester.getCenter(find.byKey(const Key('scan.mode.photo')));
      final gallery = tester.getCenter(
        find.byKey(const Key('capture.gallery')),
      );
      final search = tester.getCenter(find.byKey(const Key('capture.search')));
      expect(mode.dx, lessThan(taskbar.center.dx));
      expect(mode.dy, lessThan(profile.dy));
      for (final button in [gallery, search]) {
        expect(button.dx, greaterThan(taskbar.center.dx));
        expect(button.dy, lessThan(library.dy));
      }
      expect(gallery.dy, lessThan(search.dy));

      await tapKey(tester, 'capture.search');
      expect(find.byKey(const Key('search.field')), findsOneWidget);
    });

    for (final (kind, label) in [
      (RecognitionOutcomeKind.tooBlurry, 'blurry'),
      (RecognitionOutcomeKind.notRecognised, 'not recognised'),
    ]) {
      testWidgets('Retake photo goes back to the camera ($label)', (
        tester,
      ) async {
        final camera = FakeCamera()..result = capturedPhoto();
        await pumpApp(
          tester,
          dependencies: testDependencies(camera: camera, script: [kind]),
        );

        await tapKey(tester, 'capture.shutter');
        await tester.tap(find.text('Retake photo'));
        await tester.pumpAndSettle();

        expect(camera.captureCalls, 1);
        expect(find.byType(ScanFlowScreen), findsNothing);
        expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
      });
    }

    testWidgets('on other pages the middle button opens the camera', (
      tester,
    ) async {
      await pumpApp(tester, dependencies: testDependencies(signedIn: true));
      await tapKey(tester, 'taskbar.library');
      expect(find.byKey(const Key('taskbar.scan')), findsOneWidget);

      await tapKey(tester, 'taskbar.scan');
      expect(find.byKey(const Key('capture.shutter')), findsOneWidget);
      expect(find.byKey(const Key('scan.history')), findsOneWidget);
    });
  });
}
