import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:jamscan/services/catalogue_api.dart';

void main() {
  late Directory folder;
  late String photo;

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('catalogue_api_test');
    photo = '${folder.path}/photo.jpg';
    await File(photo).writeAsBytes([0xFF, 0xD8, 0xFF, 1, 2, 3]);
  });

  tearDown(() => folder.delete(recursive: true));

  HttpCatalogueApi api(MockClientHandler handler) => HttpCatalogueApi(
    Uri.parse('http://server/api/'),
    client: MockClient(handler),
  );

  test('posts the release id and the photo', () async {
    late http.Request sent;
    final status = await api((request) async {
      sent = request;
      return http.Response(
        jsonEncode({'status': 'queued', 'inliers': 31}),
        200,
      );
    }).suggest('1234', photo);

    expect(status, AdditionStatus.queued);
    expect(sent.method, 'POST');
    expect(sent.url.toString(), 'http://server/api/catalogue/additions');
    final body = latin1.decode(sent.bodyBytes);
    expect(body, contains('name="release_id"'));
    expect(body, contains('1234'));
    expect(body, contains('name="image"; filename="photo.jpg"'));
  });

  test('reads every status', () {
    expect(
      parseAdditionStatus({'status': 'already_known'}),
      AdditionStatus.alreadyKnown,
    );
    expect(
      parseAdditionStatus({'status': 'already_queued'}),
      AdditionStatus.alreadyQueued,
    );
    expect(parseAdditionStatus({'status': 'no_cover'}), AdditionStatus.noCover);
    expect(
      parseAdditionStatus({'status': 'not_verified'}),
      AdditionStatus.notVerified,
    );
    expect(parseAdditionStatus({'status': 'later'}), AdditionStatus.failed);
    expect(parseAdditionStatus([]), AdditionStatus.failed);
  });

  test('albums without a Discogs id are not sent', () async {
    var requests = 0;
    final client = api((request) async {
      requests++;
      return http.Response('{}', 200);
    });
    expect(await client.suggest('local-7', photo), AdditionStatus.failed);
    expect(await client.suggest('0', photo), AdditionStatus.failed);
    expect(requests, 0);
  });

  test('errors, missing photos and bad answers become failed', () async {
    expect(
      await api((_) async => http.Response('down', 503)).suggest('1', photo),
      AdditionStatus.failed,
    );
    expect(
      await api((_) async => http.Response('not json', 200))
          .suggest('1', photo),
      AdditionStatus.failed,
    );
    expect(
      await api((_) async => throw http.ClientException('offline'))
          .suggest('1', photo),
      AdditionStatus.failed,
    );
    expect(
      await api((_) async => http.Response('{}', 200))
          .suggest('1', '${folder.path}/missing.jpg'),
      AdditionStatus.failed,
    );
  });
}
