import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/spotify_account.dart';
import 'package:jamscan/services/streaming_platform.dart';
import 'package:jamscan/services/streaming_service.dart';
import 'package:jamscan/state/auth_controller.dart';
import 'package:jamscan/state/preview_player.dart';

import '../support/fake_preview_audio.dart';
import '../support/test_app.dart';

class _Platform extends StreamingPlatform {
  final opened = <Uri>[];
  bool deny = false;
  bool canLaunch = true;
  @override
  Future<bool> open(Uri url) async {
    opened.add(url);
    return canLaunch;
  }

  @override
  Future<Uri?> authorize(Uri url) async {
    return Uri.parse(
      '${SpotifyAccount.redirect}?state=${url.queryParameters['state']}&${deny ? 'error=access_denied' : 'code=test'}',
    );
  }
}

void main() {
  late _Platform platform;
  late PreviewPlayer player;
  late FakePreviewAudio audio;
  late StreamingService service;
  late AuthController auth;
  late Future<http.Response> Function() lookup;

  Future<void> start(WidgetTester tester, {bool configured = false}) async {
    FlutterSecureStorage.setMockInitialValues({});
    auth = AuthController.mock(signedInAsDemo: configured);
    platform = _Platform();
    audio = FakePreviewAudio();
    player = PreviewPlayer(audioFactory: () => audio);
    lookup = () async => http.Response('{"results":[]}', 200);
    service = StreamingService(
      auth,
      clientId: configured ? 'client' : '',
      platform: platform,
      client: MockClient((request) async {
        if (request.url.path == '/api/token') {
          return http.Response(
            jsonEncode({
              'access_token': 'access',
              'refresh_token': 'refresh',
              'expires_in': 3600,
            }),
            200,
          );
        }
        return lookup();
      }),
    );
    await pumpApp(
      tester,
      dependencies: testDependencies(
        auth: auth,
        streaming: service,
        player: player,
        catalog: PreviewCatalog(),
      ),
    );
  }

  Future<void> details(WidgetTester tester) async {
    await showResultViaSearch(tester, query: 'test', title: 'Test album');
    await tester.tap(find.text('Learn more'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Play preview').first);
    await tester.pumpAndSettle();
    expect(audio.limit, const Duration(seconds: 30));
    expect(player.isPlaying, isTrue);
  }

  Future<void> settings(WidgetTester tester) async {
    await tapKey(tester, 'taskbar.profile');
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'guest opens an exact Apple album and a prefilled Spotify search',
    (tester) async {
      await start(tester);
      await details(tester);
      lookup = () async => http.Response(
        '{"results":[{"collectionName":"Test album","artistName":"Test artist","collectionId":123}]}',
        200,
      );
      await tapKey(tester, 'stream.apple');
      expect(platform.opened.single.host, 'music.apple.com');
      expect(platform.opened.single.path, endsWith('/album/123'));
      await tapKey(tester, 'stream.spotify');
      expect(platform.opened.last.pathSegments, [
        'search',
        'Test artist Test album',
        'albums',
      ]);
      expect(player.isPlaying, isTrue);
    },
  );

  testWidgets(
    'missing albums and a failed browser launch leave the preview usable',
    (tester) async {
      await start(tester);
      await details(tester);
      await tapKey(tester, 'stream.apple');
      expect(find.text('No exact album match on Apple Music.'), findsOneWidget);
      expect(platform.opened, isEmpty);
      platform.canLaunch = false;
      await tester.tap(find.widgetWithText(SnackBarAction, 'Search'));
      await tester.pumpAndSettle();
      expect(
        platform.opened.single.queryParameters['term'],
        'Test artist Test album',
      );
      expect(find.textContaining('Could not open Apple Music'), findsOneWidget);
      expect(player.isPlaying, isTrue);
      expect(audio.disposed, isFalse);
      await tester.tap(find.byTooltip('Pause preview').first);
      await tester.pumpAndSettle();
      expect(player.isPlaying, isFalse);
    },
  );

  testWidgets(
    'a late match after leaving Album Details cannot launch another app',
    (tester) async {
      await start(tester);
      await details(tester);
      final response = Completer<http.Response>();
      lookup = () => response.future;
      await tester.tap(find.byKey(const Key('stream.apple')));
      await tester.pump();
      await tester.pageBack();
      await tester.pumpAndSettle();
      response.complete(
        http.Response(
          '{"results":[{"collectionName":"Test album","artistName":"Test artist","collectionId":123}]}',
          200,
        ),
      );
      await tester.pumpAndSettle();
      expect(platform.opened, isEmpty);
    },
  );

  testWidgets('Settings handles denial, retry, unlink and profile deletion', (
    tester,
  ) async {
    await start(tester, configured: true);
    await settings(tester);
    final track = previewTrack('A1');
    await player.play(previewAlbum([track]), track);
    platform.deny = true;
    await tapKey(tester, 'settings.spotify');
    expect(find.textContaining('Spotify was not linked'), findsOneWidget);
    expect(player.isPlaying, isTrue);
    expect(audio.limit, const Duration(seconds: 30));
    platform.deny = false;
    await tapKey(tester, 'settings.spotify');
    expect(find.text('Unlink Spotify'), findsOneWidget);
    await tapKey(tester, 'settings.spotify');
    expect(find.text('Link Spotify'), findsOneWidget);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
    await tapKey(tester, 'settings.spotify');
    await waitForSnackBarToClose(tester);
    await tester.ensureVisible(find.text('Delete account'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete account'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Delete account'));
    await tester.pumpAndSettle();
    expect(auth.isSignedIn, isFalse);
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });

  testWidgets(
    'linked Spotify opens a matching album and handles provider outages',
    (tester) async {
      await start(tester, configured: true);
      await service.spotify.link();
      await details(tester);
      expect(find.text('Spotify'), findsOneWidget);
      lookup = () async => http.Response(
        '{"albums":{"items":[{"name":"Test album","artists":[{"name":"Test artist"}],"id":"1234567890abcdefghijAB"}]}}',
        200,
      );
      await tapKey(tester, 'stream.spotify');
      expect(
        platform.opened.single.toString(),
        'https://open.spotify.com/album/1234567890abcdefghijAB',
      );
      lookup = () async => http.Response('unavailable', 503);
      await tapKey(tester, 'stream.spotify');
      expect(find.text('Could not reach Spotify.'), findsOneWidget);
      expect(platform.opened, hasLength(1));
      expect(player.isPlaying, isTrue);
    },
  );
}
