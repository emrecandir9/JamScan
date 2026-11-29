import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:jamscan/services/gallery_import_service.dart';

import '../support/test_app.dart';

void main() {
  testWidgets('gallery button offers Photo and Video', (tester) async {
    await pumpApp(tester);

    await tapKey(tester, 'capture.gallery');

    expect(find.byKey(const Key('gallery.photo')), findsOneWidget);
    expect(find.byKey(const Key('gallery.video')), findsOneWidget);
  });

  testWidgets('a guest choosing Video sees the sign-in prompt', (tester) async {
    final gallery = FakeGallery();
    await pumpApp(tester, dependencies: testDependencies(gallery: gallery));

    await tapKey(tester, 'capture.gallery');
    await tapKey(tester, 'gallery.video');

    expect(find.text('Sign in to import your shelf'), findsOneWidget);
    expect(gallery.videoCalls, 0);
  });

  testWidgets('a picked video opens the import screen', (tester) async {
    final gallery = FakeGallery()
      ..videoResult = GalleryImportResult(
        GalleryImportStatus.selected,
        image: XFile('/nonexistent/shelf.mov'),
      );
    await pumpApp(
      tester,
      dependencies: testDependencies(signedIn: true, gallery: gallery),
    );

    await tapKey(tester, 'capture.gallery');
    await tapKey(tester, 'gallery.video');

    expect(find.byKey(const Key('videoImport.screen')), findsOneWidget);
  });

  testWidgets('a failed video pick shows an error', (tester) async {
    final gallery = FakeGallery()
      ..videoResult = const GalleryImportResult(GalleryImportStatus.failed);
    await pumpApp(
      tester,
      dependencies: testDependencies(signedIn: true, gallery: gallery),
    );

    await tapKey(tester, 'capture.gallery');
    await tapKey(tester, 'gallery.video');

    expect(
      find.text('Could not import the video. Please try again.'),
      findsOneWidget,
    );
  });

  testWidgets('empty library offers Import a shelf video', (tester) async {
    final deps = testDependencies();
    await deps.auth.register(
      displayName: 'Sam',
      email: 'sam@example.com',
      password: 'longenough',
    );
    await pumpApp(tester, dependencies: deps);
    await tapKey(tester, 'capture.library');

    expect(find.text('Your library is empty'), findsOneWidget);
    expect(find.text('Import a shelf video'), findsOneWidget);
  });
}
