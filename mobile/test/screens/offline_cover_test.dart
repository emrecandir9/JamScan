import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/app_scope.dart';
import 'package:jamscan/data/cover_cache.dart';
import 'package:jamscan/models/library.dart';
import 'package:jamscan/screens/album/album_details_screen.dart';
import 'package:jamscan/routing/app_routes.dart';
import 'package:jamscan/widgets/album_art.dart';

import '../data/cover_cache_test.dart' show album, jpeg;
import '../support/test_app.dart';

/// A 1 x 1 PNG, so the stored cover decodes like a real one.
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
  0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00,
  0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

void main() {
  late Directory dir;
  late List<Uri> requests;
  late Uint8List body;

  CoverCache cache() => CoverCache(
    directory: () async => dir,
    client: MockClient((request) async {
      requests.add(request.url);
      return http.Response.bytes(body, 200);
    }),
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('offline_cover_test');
    requests = [];
    body = _png;
  });

  tearDown(() => dir.deleteSync(recursive: true));

  ImageProvider coverImage(WidgetTester tester) {
    // The outermost image is the one AlbumArt chose; a failed file image
    // shows the online one inside it.
    final image = tester.widget<Image>(
      find
          .descendant(of: find.byType(AlbumArt), matching: find.byType(Image))
          .first,
    );
    return image.image;
  }

  Future<void> pumpArt(WidgetTester tester, AppDependencies deps) {
    return tester.pumpWidget(
      AppScope(
        dependencies: deps,
        child: MaterialApp(home: AlbumArt(album: album('1'), size: 96)),
      ),
    );
  }

  testWidgets('shows the stored cover first, the online one otherwise', (
    tester,
  ) async {
    final covers = cache();
    // Read the folder outside the fake clock, where file access completes.
    await tester.runAsync(covers.init);
    final deps = testDependencies(covers: covers);
    addTearDown(deps.dispose);

    await pumpArt(tester, deps);
    expect(coverImage(tester), isA<NetworkImage>());

    final stored = await tester.runAsync(() => covers.ensure(album('1')));
    await tester.pump();
    final local = coverImage(tester);
    expect(local, isA<FileImage>());
    expect((local as FileImage).file.path, stored!.path);
  });

  testWidgets('a damaged stored cover falls back and is removed', (
    tester,
  ) async {
    body = jpeg(); // valid header, but not a decodable image
    final covers = cache();
    // Read the folder outside the fake clock, where file access completes.
    await tester.runAsync(covers.init);
    final deps = testDependencies(covers: covers);
    addTearDown(deps.dispose);
    await tester.runAsync(() => covers.ensure(album('1')));

    await tester.runAsync(() async {
      await pumpArt(tester, deps);
      // Let the file be read and fail to decode.
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    // The removal finishes over a few frames: decode error, delete, notify.
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pump();

    expect(covers.fileFor(album('1')), isNull);
    expect(coverImage(tester), isA<NetworkImage>());
  });

  testWidgets('opening Album Details stores the cover', (tester) async {
    final covers = cache();
    // Read the folder outside the fake clock, where file access completes.
    await tester.runAsync(covers.init);
    final deps = testDependencies(covers: covers);
    addTearDown(deps.dispose);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        AppScope(
          dependencies: deps,
          child: MaterialApp(
            home: AlbumDetailsScreen(args: AlbumDetailsArgs(album("8"))),
          ),
        ),
      );
      await waitFor(() => covers.fileFor(album('8')) != null);
    });

    expect(requests, hasLength(1));
    expect(covers.fileFor(album('8')), isNotNull);
  });

  testWidgets('saving an album to a list stores its cover', (tester) async {
    final covers = cache();
    // Read the folder outside the fake clock, where file access completes.
    await tester.runAsync(covers.init);
    final deps = testDependencies(covers: covers, signedIn: true);
    addTearDown(deps.dispose);

    await tester.runAsync(() async {
      final list = await deps.library.createList('Crate', ListKind.collection);
      await deps.library.addAlbum(listId: list, album: album('11'));
      await waitFor(() => covers.fileFor(album('11')) != null);
    });

    expect(covers.fileFor(album('11')), isNotNull);
    expect(requests.where((url) => url.path.endsWith('/11.jpg')), hasLength(1));
  });
}

/// Waits in real time until [done], for at most [limit]. A fixed delay is
/// not enough: downloads and file writes take longer when many tests run
/// at once.
Future<void> waitFor(
  bool Function() done, {
  Duration limit = const Duration(seconds: 5),
}) async {
  final end = DateTime.now().add(limit);
  while (!done() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
