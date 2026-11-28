import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/providers/immich/immich_backend.dart';
import 'package:ncloud/providers/immich/immich_client.dart';

/// Runs against a real Immich server. Set IMMICH_LIVE=true, IMMICH_URL and
/// IMMICH_API_KEY; it is skipped otherwise.
void main() {
  final live = Platform.environment['IMMICH_LIVE'] == 'true';
  final url = Platform.environment['IMMICH_URL'] ?? 'http://127.0.0.1:2283';
  final key = Platform.environment['IMMICH_API_KEY'] ?? '';

  test(
    'the live server answers, lists the timeline, and serves an asset',
    () async {
      final client = ImmichClient(server: Uri.parse(url), apiKey: key);
      addTearDown(client.close);
      expect(await client.ping(), isTrue);

      final months = await client.timelineBuckets();
      expect(months, isNotEmpty);
      final bucket = await client.timelineBucket(months.first.timeBucket);
      expect(bucket.ids, isNotEmpty);

      final id = bucket.ids.first;
      final thumbnail = await client.thumbnail(id);
      expect(thumbnail, isNotEmpty);
      final original = await client.original(id);
      expect(original.length, greaterThan(0));
      expect(original, isA<Uint8List>());
    },
    skip: live ? false : 'set IMMICH_LIVE=true to run against a live server',
  );

  test('an upload to the live server is listed in the timeline', () async {
    final client = ImmichClient(server: Uri.parse(url), apiKey: key);
    addTearDown(client.close);
    final bytes = File('/tmp/ncseed/photo-2.png').readAsBytesSync();
    final id = await client.upload(
      deviceAssetId: 'live-test-${DateTime.now().microsecondsSinceEpoch}',
      deviceId: 'ncloud-live-test',
      created: DateTime.utc(2025, 11, 28, 10),
      modified: DateTime.utc(2025, 11, 28, 10),
      filename: 'photo-2.png',
      bytes: bytes,
    );
    final bucket = await client.timelineBucket('2025-11-01');
    expect(bucket.ids, contains(id));
  }, skip: live ? false : 'set IMMICH_LIVE=true to run against a live server');

  test(
    'the adapter signs in, pages the timeline, and previews a photo on the live server',
    () async {
      final backend = ImmichBackend();
      addTearDown(backend.close);
      final account = await backend.authenticate(
        Uri.parse(url),
        'admin@ncloud.test',
        key,
      );
      final page = await backend.timeline(
        account,
        const TimelineQuery.page(limit: 5),
      );
      expect(page!.items, isNotEmpty);
      final previews = await backend.previews(
        account,
        page.items!.take(1).toList(),
      );
      expect(previews.single, isNotNull);
      expect(previews.single!.length, greaterThan(0));
    },
    skip: live ? false : 'set IMMICH_LIVE=true to run against a live server',
  );
}
