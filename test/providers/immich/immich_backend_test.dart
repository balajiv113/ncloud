import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/providers/immich/immich_backend.dart';
import 'package:ncloud/providers/immich/immich_client.dart';

ImmichAccount _account() => ImmichAccount(
  server: Uri.parse('https://photos.example.net'),
  apiKey: 'key',
  userId: 'u1',
  displayName: 'Alice',
);

/// A backend whose every request goes to [handler].
ImmichBackend _backend(
  Future<http.Response> Function(http.Request request) handler,
) => ImmichBackend(
  clientFor: (account) => ImmichClient(
    server: account.server,
    apiKey: account.apiKey,
    transport: MockClient(handler),
  ),
);

void main() {
  test('an API key signs in and names the account after its user', () async {
    final backend = _backend((request) async {
      expect(request.url.path, '/api/users/me');
      expect(request.headers['x-api-key'], 'key');
      return http.Response(jsonEncode({'id': 'u1', 'name': 'Alice'}), 200);
    });
    final account = await backend.authenticate(
      Uri.parse('https://photos.example.net'),
      'alice@example.net',
      'key',
    );
    expect(account.storageKey, 'https://photos.example.net|u1');
    expect(account.displayName, 'Alice');
  });

  test('a refused API key is reported as a sign-in failure', () async {
    final backend = _backend((request) async => http.Response('', 401));
    expect(
      () => backend.authenticate(
        Uri.parse('https://photos.example.net'),
        'x',
        'bad',
      ),
      throwsA(isA<CloudException>().having((e) => e.statusCode, 'status', 401)),
    );
  });

  test('the timeline pages through the months, newest first', () async {
    final backend = _backend((request) async {
      if (request.url.path == '/api/timeline/buckets') {
        return http.Response(
          jsonEncode([
            {'timeBucket': '2025-11-01', 'count': 2},
            {'timeBucket': '2025-10-01', 'count': 1},
          ]),
          200,
        );
      }
      final month = request.url.queryParameters['timeBucket'];
      if (month == '2025-11-01') {
        return http.Response(
          jsonEncode({
            'id': ['a', 'b'],
            'isImage': [true, false],
            'isFavorite': [true, false],
            'fileCreatedAt': ['2025-11-03T10:00:00', '2025-11-02T10:00:00'],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'id': ['c'],
          'isImage': [true],
          'isFavorite': [false],
          'fileCreatedAt': ['2025-10-01T10:00:00'],
        }),
        200,
      );
    });

    final first = await backend.timeline(
      _account(),
      const TimelineQuery.page(limit: 2),
    );
    expect(first!.items!.map((f) => f.id), ['a', 'b']);
    expect(first.items!.first.favorite, isTrue);
    expect(first.items!.last.isVideo, isTrue);
    expect(first.nextCursor, '1');

    final second = await backend.timeline(
      _account(),
      TimelineQuery.page(limit: 2, cursor: first.nextCursor),
    );
    expect(second!.items!.map((f) => f.id), ['c']);
    expect(second.nextCursor, isNull);
  });

  test(
    'an indexed timeline is not offered, so the app pages instead',
    () async {
      final backend = _backend((request) async => http.Response('', 500));
      expect(await backend.timeline(_account(), const TimelineQuery()), isNull);
    },
  );

  test('a failed thumbnail is null and the others still come back', () async {
    final backend = _backend((request) async {
      if (request.url.path == '/api/assets/bad/thumbnail') {
        return http.Response('', 404);
      }
      return http.Response.bytes([7, 8], 200);
    });
    final files = [
      CloudFile(
        path: const ['Immich', 'ok'],
        name: 'ok',
        isDirectory: false,
        id: 'ok',
      ),
      CloudFile(
        path: const ['Immich', 'bad'],
        name: 'bad',
        isDirectory: false,
        id: 'bad',
      ),
    ];
    final previews = await backend.previews(_account(), files);
    expect(previews[0], Uint8List.fromList([7, 8]));
    expect(previews[1], isNull);
  });

  test('an upload sends the file and returns the new asset id', () async {
    final backend = _backend((request) async {
      expect(request.url.path, '/api/assets');
      return http.Response(
        jsonEncode({'id': 'new-1', 'status': 'created'}),
        201,
      );
    });
    final result = await backend.uploadNew(
      _account(),
      const ['Imports', 'a.jpg'],
      Stream.value([1, 2, 3]),
      3,
      modified: DateTime.utc(2025, 11, 2),
    );
    expect(result.fileId, 'new-1');
  });

  test('favorites and deletes are sent to the server', () async {
    final sent = <String>[];
    final backend = _backend((request) async {
      sent.add('${request.method} ${request.url.path} ${request.body}');
      return http.Response('', 204);
    });
    final file = CloudFile(
      path: const ['Immich', 'a'],
      name: 'a',
      isDirectory: false,
      id: 'a',
    );
    await backend.setFavorite(_account(), file, true);
    await backend.delete(_account(), file);
    expect(sent, [
      'PUT /api/assets {"ids":["a"],"isFavorite":true}',
      'DELETE /api/assets {"ids":["a"],"force":false}',
    ]);
  });

  test(
    'folders and sharing report that Immich does not support them',
    () async {
      final backend = _backend((request) async => http.Response('', 500));
      expect(
        () => backend.listFolder(_account(), const ['Photos']),
        throwsA(isA<CloudException>()),
      );
      expect(
        () => backend.createLink(
          _account(),
          CloudFile(path: const ['Immich', 'a'], name: 'a', isDirectory: false),
        ),
        throwsA(isA<CloudException>()),
      );
    },
  );

  test('the capabilities cover photos and deletion only', () {
    final caps = (ImmichBackend() as CloudDescribed).capabilities;
    expect(caps.photos, isTrue);
    expect(caps.deleteFiles, isTrue);
    expect(caps.files, isFalse);
    expect(caps.sharing, isFalse);
    expect(caps.trash, isFalse);
  });

  test('a saved Immich account comes back unchanged', () {
    final backend = ImmichBackend();
    final restored = backend.restoreAccount(_account().encode());
    expect(restored.storageKey, _account().storageKey);
    expect(restored.displayName, 'Alice');
  });

  test('a saved account of another provider is refused', () {
    expect(
      () => ImmichBackend().restoreAccount(
        jsonEncode({'provider': 'nextcloud', 'server': 'https://x'}),
      ),
      throwsA(isA<CloudException>()),
    );
  });
}
