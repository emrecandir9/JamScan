import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/services/catalogue_api.dart';
import 'package:jamscan/services/recognition_service.dart';

import '../support/test_app.dart';

class FakeCatalogueApi implements CatalogueApi {
  FakeCatalogueApi(this.status);

  final AdditionStatus status;
  final calls = <(String, String)>[];

  @override
  Future<AdditionStatus> suggest(String releaseId, String photoPath) async {
    calls.add((releaseId, photoPath));
    return status;
  }
}

/// S3-06: an album picked by manual search after a failed photo scan is
/// offered to the catalogue with that photo.
void main() {
  Future<void> pickAfterFailedScan(
    WidgetTester tester,
    FakeCatalogueApi api, {
    bool signedIn = true,
  }) async {
    final camera = FakeCamera()..result = capturedPhoto();
    final deps = await pumpApp(
      tester,
      dependencies: testDependencies(
        signedIn: signedIn,
        camera: camera,
        script: const [RecognitionOutcomeKind.notRecognised],
        catalogueAdditions: api,
      ),
    );
    await tapKey(tester, 'capture.shutter');
    await tester.tap(find.text('Search manually'));
    await tester.pumpAndSettle();
    // The photo is shown while searching, to compare with the results.
    expect(find.text('Search for the cover in this picture.'), findsOneWidget);
    expect(deps.catalogueAdditions, same(api));

    await tester.enterText(find.byKey(const Key('search.field')), 'blue train');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Blue Train'));
    await tester.pumpAndSettle();
  }

  testWidgets('the picked album is offered with the photo', (tester) async {
    final api = FakeCatalogueApi(AdditionStatus.queued);
    await pickAfterFailedScan(tester, api);

    expect(inResultCard('John Coltrane · 1957 · Vinyl LP'), findsOneWidget);
    expect(api.calls, hasLength(1));
    expect(api.calls.single.$2, testPhotoPath);
    expect(
      find.text(
        'Thanks! Blue Train will be recognised after the next catalogue '
        'update.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a cover the server did not verify shows nothing', (
    tester,
  ) async {
    final api = FakeCatalogueApi(AdditionStatus.notVerified);
    await pickAfterFailedScan(tester, api);

    expect(api.calls, hasLength(1));
    expect(find.byType(SnackBar), findsNothing);
    expect(inResultCard('John Coltrane · 1957 · Vinyl LP'), findsOneWidget);
  });

  testWidgets('a guest picking an album offers nothing (S4-06)', (
    tester,
  ) async {
    final api = FakeCatalogueApi(AdditionStatus.queued);
    await pickAfterFailedScan(tester, api, signedIn: false);

    expect(inResultCard('John Coltrane · 1957 · Vinyl LP'), findsOneWidget);
    expect(api.calls, isEmpty);
  });

  testWidgets('a plain manual search offers nothing', (tester) async {
    final api = FakeCatalogueApi(AdditionStatus.queued);
    await pumpApp(
      tester,
      dependencies: testDependencies(catalogueAdditions: api),
    );

    await showResultViaSearch(tester, query: 'blue train', title: 'Blue Train');

    expect(inResultCard('John Coltrane · 1957 · Vinyl LP'), findsOneWidget);
    expect(api.calls, isEmpty);
  });
}
