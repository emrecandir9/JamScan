import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/spotify_account.dart';
import 'package:jamscan/services/streaming_platform.dart';
import 'package:jamscan/services/streaming_service.dart';
import 'package:jamscan/state/auth_controller.dart';

import '../support/fake_preview_audio.dart';

class Login extends StreamingPlatform {
  Uri? request;
  Future<Uri?> Function(Uri)? reply;

  @override
  Future<Uri?> authorize(Uri url) async {
    request = url;
    if (reply != null) return reply!(url);
    return Uri.parse(
      '${SpotifyAccount.redirect}?state=${url.queryParameters['state']}&code=abc',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final album = previewAlbum([]);
  late AuthController auth;
  late Login login;
  late Map<String, String> secure;
  late List<http.Request> calls;
  late StreamingService service;
  const id = '1234567890abcdefghijAB';
  var invalidGrant = false;

  StreamingService create({String clientId = 'client'}) {
    return StreamingService(
      auth,
      clientId: clientId,
      platform: login,
      client: MockClient((request) async {
        calls.add(request);
        if (request.url.host == 'accounts.spotify.com') {
          expect(request.url.path, '/api/token');
          expect(request.bodyFields.containsKey('client_secret'), isFalse);
          expect(request.bodyFields['client_id'], 'client');
          if (invalidGrant) {
            return http.Response('{"error":"invalid_grant"}', 400);
          }
          return http.Response(
            jsonEncode({
              'access_token': 'access',
              'expires_in': 3600,
              if (request.bodyFields['grant_type'] == 'authorization_code')
                'refresh_token': 'refresh',
            }),
            200,
          );
        }
        if (request.url.host == 'api.spotify.com') {
          expect(request.headers['Authorization'], 'Bearer access');
          expect(request.url.queryParameters['type'], 'album');
          expect(
            request.url.queryParameters['q'],
            'album:Test album artist:Test artist',
          );
          Map<String, Object> item(String artist, String key) => {
            'name': 'TEST ALBUM',
            'artists': [
              {'name': artist},
            ],
            'id': key,
          };
          return http.Response(
            jsonEncode({
              'albums': {
                'items': [
                  item('Other artist', 'aaaaaaaaaaaaaaaaaaaaaa'),
                  item('Test artist', '../../bogus'),
                  {
                    ...item('Test artist', 'bbbbbbbbbbbbbbbbbbbbbb'),
                    'is_playable': false,
                  },
                  item('test artist', id),
                ],
              },
            }),
            200,
          );
        }
        expect(request.url.host, 'itunes.apple.com');
        expect(request.headers.containsKey('Authorization'), isFalse);
        expect(request.url.queryParameters['entity'], 'album');
        return http.Response(
          jsonEncode({
            'results': [
              {
                'collectionId': 12,
                'artistName': 'Another',
                'collectionName': 'Test album',
              },
              {
                'collectionId': 13,
                'artistName': 'Test artist',
                'collectionName': 'Test album deluxe',
              },
              {
                'collectionId': 14,
                'artistName': 'test  artist',
                'collectionName': 'Test Album',
                'collectionViewUrl': 'https://example.test/evil',
              },
            ],
          }),
          200,
        );
      }),
    );
  }

  setUp(() async {
    invalidGrant = false;
    secure = {};
    FlutterSecureStorage.setMockInitialValues(secure);
    auth = AuthController.mock(signedInAsDemo: true);
    login = Login();
    calls = [];
    service = create();
    await service.spotify.ready;
  });
  tearDown(() {
    service.dispose();
    auth.dispose();
  });

  test('official Spotify PKCE redirect, direct album matches and no token sent to Apple', () async {
    await service.spotify.link();
    final request = login.request!;
    expect(request.origin, 'https://accounts.spotify.com');
    expect(request.path, '/authorize');
    expect(request.queryParameters['state']!.length, greaterThanOrEqualTo(32));
    expect(request.queryParameters['code_challenge_method'], 'S256');
    final fields = calls.single.bodyFields;
    expect(fields['redirect_uri'], SpotifyAccount.redirect);
    expect(fields['code'], 'abc');
    final digest = await Sha256().hash(ascii.encode(fields['code_verifier']!));
    expect(
      request.queryParameters['code_challenge'],
      base64Url.encode(digest.bytes).replaceAll('=', ''),
    );
    expect(
      await service.resolve(album, MusicProvider.spotify),
      Uri.parse('https://open.spotify.com/album/$id'),
    );
    final apple = await service.resolve(album, MusicProvider.apple);
    expect(apple!.host, 'music.apple.com');
    expect(apple.path, endsWith('/album/14'));
    expect((await const FlutterSecureStorage().readAll()).values, ['refresh']);
  });

  test('a second profile and guests cannot use the saved connection', () async {
    await service.spotify.link();
    await auth.signOut();
    await service.spotify.link();
    expect(await service.spotify.accessToken(), isNull);
    await auth.register(
      displayName: 'B',
      email: 'other@example.org',
      password: 'password123',
    );
    await service.spotify.ready;
    expect(service.spotify.linked, isFalse);
    await service.spotify.link();
    expect((await const FlutterSecureStorage().readAll()).length, 2);
    await service.spotify.unlink();
    expect(service.spotify.linked, isFalse);
    await auth.signOut();
    await auth.signIn(
      email: AuthController.demoEmail,
      password: AuthController.demoPassword,
    );
    await service.spotify.ready;
    expect(service.spotify.linked, isTrue);
    expect(await service.spotify.accessToken(), 'access');
    expect(calls.last.bodyFields['refresh_token'], 'refresh');
    await service.spotify.unlink();
    expect(await const FlutterSecureStorage().readAll(), isEmpty);
  });

  test(
    'restores a link across restart and clears a revoked refresh token',
    () async {
      await service.spotify.link();
      service.dispose();
      service = create();
      await service.spotify.ready;
      expect(service.spotify.linked, isTrue);
      invalidGrant = true;
      await expectLater(service.spotify.accessToken(), throwsFormatException);
      expect(service.spotify.linked, isFalse);
      expect(await const FlutterSecureStorage().readAll(), isEmpty);
    },
  );

  test('no client ID leaves links usable without attempting login', () async {
    service.dispose();
    service = create(clientId: '');
    await service.spotify.link();
    expect(login.request, isNull);
    expect(service.search(album, MusicProvider.spotify).pathSegments, [
      'search',
      'Test artist Test album',
      'albums',
    ]);
    expect(await service.resolve(album, MusicProvider.apple), isNotNull);
  });

  test('denial, wrong state, foreign callbacks and cancellation never exchange a code', () async {
    for (final response in [
      null,
      'com.jamscan.spotify://callback?state=bad&code=x',
      'other://callback?code=x&state=STATE',
      'com.jamscan.spotify://callback?error=access_denied&state=STATE',
    ]) {
      login.reply = (url) async => response == null
          ? null
          : Uri.parse(
              response.replaceAll('STATE', url.queryParameters['state']!),
            );
      await service.spotify.link();
      expect(service.spotify.error, isNotNull);
      expect(service.spotify.linked, isFalse);
    }
    expect(calls, isEmpty);
  });

  test('late OAuth callback after logout and re-login is ignored', () async {
    final reply = Completer<Uri?>();
    final sent = Completer<Uri>();
    login.reply = (url) {
      sent.complete(url);
      return reply.future;
    };
    final linking = service.spotify.link();
    final url = await sent.future;
    await auth.signOut();
    await auth.signIn(
      email: AuthController.demoEmail,
      password: AuthController.demoPassword,
    );
    await service.spotify.ready;
    reply.complete(
      Uri.parse(
        '${SpotifyAccount.redirect}?state=${url.queryParameters['state']}&code=abc',
      ),
    );
    await linking;
    expect(calls, isEmpty);
    expect(service.spotify.linked, isFalse);
  });

  test(
    'platform accepts only provider HTTPS links and returns OAuth callback',
    () async {
      final platform = StreamingPlatform();
      const channel = MethodChannel('jamscan/streaming');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final opened = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'open');
        opened.complete();
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final url in [
        'https://malicious.test',
        'http://open.spotify.com',
        'https://music.apple.com:444/album',
        'https://user@open.spotify.com',
      ]) {
        expect(await platform.open(Uri.parse(url)), isFalse);
      }
      final result = platform.authorize(
        Uri.parse('https://accounts.spotify.com/authorize'),
      );
      await opened.future;
      const redirect = 'com.jamscan.spotify://callback?code=ok';
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('spotifyCallback', redirect),
        ),
        (_) {},
      );
      expect(await result, Uri.parse(redirect));
    },
  );
}
