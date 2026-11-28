import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/providers/immich/immich_client.dart';

void main() {
  final server = Uri.parse('https://photos.example.net');

  test('the timeline lists months and the ids in each month', () async {
    final client = ImmichClient(
      server: server,
      apiKey: 'key',
      transport: MockClient((request) async {
        expect(request.headers['x-api-key'], 'key');
        if (request.url.path == '/api/timeline/buckets') {
          return http.Response(
            jsonEncode([
              {'timeBucket': '2025-11-01', 'count': 2},
            ]),
            200,
          );
        }
        if (request.url.path == '/api/timeline/bucket') {
          expect(request.url.queryParameters['timeBucket'], '2025-11-01');
          return http.Response(
            jsonEncode({
              'id': ['a', 'b'],
              'isImage': [true, true],
            }),
            200,
          );
        }
        return http.Response('', 404);
      }),
    );
    addTearDown(client.close);

    final months = await client.timelineBuckets();
    expect(months.single.timeBucket, '2025-11-01');
    expect(months.single.count, 2);
    final bucket = await client.timelineBucket('2025-11-01');
    expect(bucket.ids, ['a', 'b']);
  });

  test('a path prefix on the server address is kept', () async {
    final client = ImmichClient(
      server: Uri.parse('https://example.net/immich/'),
      apiKey: 'key',
      transport: MockClient((request) async {
        expect(request.url.path, '/immich/api/server/ping');
        return http.Response('', 200);
      }),
    );
    addTearDown(client.close);
    expect(await client.ping(), isTrue);
  });

  test('thumbnails and originals are returned as bytes', () async {
    final client = ImmichClient(
      server: server,
      apiKey: 'key',
      transport: MockClient((request) async {
        if (request.url.path == '/api/assets/a/thumbnail') {
          expect(request.url.queryParameters['size'], 'thumbnail');
          return http.Response.bytes([1, 2], 200);
        }
        return http.Response.bytes([3, 4, 5], 200);
      }),
    );
    addTearDown(client.close);
    expect(await client.thumbnail('a'), Uint8List.fromList([1, 2]));
    expect(await client.original('a'), Uint8List.fromList([3, 4, 5]));
  });

  test('an upload returns the new asset id', () async {
    final client = ImmichClient(
      server: server,
      apiKey: 'key',
      transport: MockClient.streaming((request, body) async {
        final text = utf8.decode(await body.expand((chunk) => chunk).toList());
        expect(text, contains('name="deviceAssetId"'));
        expect(text, contains('test-photo-1'));
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(jsonEncode({'id': 'new-id', 'status': 'created'})),
          ),
          201,
        );
      }),
    );
    addTearDown(client.close);
    final id = await client.upload(
      deviceAssetId: 'test-photo-1',
      deviceId: 'ncloud-test',
      created: DateTime.utc(2025, 11, 28),
      modified: DateTime.utc(2025, 11, 28),
      filename: 'photo.png',
      bytes: Uint8List.fromList([1]),
    );
    expect(id, 'new-id');
  });

  test('a refused request throws with its status', () async {
    final client = ImmichClient(
      server: server,
      apiKey: 'bad',
      transport: MockClient((request) async => http.Response('', 401)),
    );
    addTearDown(client.close);
    expect(
      () => client.timelineBuckets(),
      throwsA(
        isA<ImmichException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
  });
}
