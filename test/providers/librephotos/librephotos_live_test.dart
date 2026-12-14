import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:http/http.dart' as http;
import 'package:ncloud/features/backup/archive/export_metadata.dart';
import 'package:ncloud/features/backup/archive/media_tags.dart';
import 'package:ncloud/discovery_models.dart';
import 'package:ncloud/providers/librephotos/librephotos_backend.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../../support/backup_fakes.dart';

void main() {
  final password = Platform.environment['NCLOUD_LP_TEST'];
  test(
    'LibrePhotos: authentication, upload, browse, originals and edits',
    () async {
      final client = LibrePhotosBackend();
      addTearDown(client.close);
      final user = await client.authenticate(
        Uri.parse('http://localhost:18092'),
        'journey',
        password!,
      );
      expect(user.displayName, isNotEmpty);
      expect(user.encode(), isNot(contains(password)));
      final now = DateTime.now().microsecondsSinceEpoch;
      final photo = image.Image(width: 256, height: 200)
        ..exif.imageIfd.imageDescription = 'fixture-$now';
      photo.exif.exifIfd[0x9003] = image.IfdValueAscii('2020:03:04 12:34:56');
      sqfliteFfiInit();
      final root = await Directory.systemTemp.createTemp('lp-journey');
      final original = File('${root.path}/geo.jpg')
        ..writeAsBytesSync(image.encodeJpg(photo));
      expect(
        writeMediaTags(
          original,
          const ExportMetadata(
            point: (latitude: 45.5, longitude: 9.25, altitude: null),
          ),
        ),
        isTrue,
      );
      final bytes = original.readAsBytesSync();
      final device = RemovableDevice(root)
        ..add('Camera/trip-$now.jpg', bytes, id: 'phone')
        ..add('Camera/notes.txt', [1, 2, 3]);
      device.entries['Camera/notes.txt'] = const DeviceEntry(
        'notes.txt',
        false,
        3,
        1700000000000,
        contentType: 'text/plain',
      );
      final journal = SyncJournal(
        path: '${root.path}/test.sqlite',
        factory: databaseFactoryFfi,
      );
      final sync = BackupController(
        client: client,
        account: () => user,
        access: device,
        journal: journal,
      );
      addTearDown(() async {
        await journal.close();
        sync.dispose();
        await root.delete(recursive: true);
      });
      await sync.load();
      await sync.add(
        'Phone',
        DeviceFolder.library(),
        const [],
        wifiOnly: false,
        removeAfterUpload: true,
      );
      final rule = sync.pairs.single;
      expect(rule.removeAfterUpload, isFalse);
      expect((await sync.preview(rule)).toUpload, 1);
      await sync.run(rule);
      expect(
        sync.progress.transferred,
        1,
        reason: '${sync.error} ${sync.results[rule.id]}',
      );
      expect(device.prompts, isEmpty);
      await sync.run(rule);
      expect(sync.progress.alreadyBackedUp, 1);
      final known = await client.importMedia(
        user,
        'trip-$now.jpg',
        bytes.length,
        () => Stream.value(bytes),
        progress: (_) {},
        check: () {},
      );
      expect(known.duplicate, isTrue);
      // Upload completion and EXIF/thumbnail indexing are separate server jobs.
      Future<TimelineResult> indexed(String hash) async {
        for (var attempt = 0; attempt < 30; attempt++) {
          final index = (await client.timeline(user, const TimelineQuery()))!;
          final page = (await client.timeline(
            user,
            TimelineQuery(dayIds: index.days!.map((d) => d.id).toList()),
          ))!;
          if (page.items!.any((f) => f.id == hash)) return page;
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        throw StateError('LibrePhotos did not index the upload');
      }

      final file = (await indexed(
        known.id,
      )).items!.singleWhere((f) => f.id == known.id);
      expect((await client.previews(user, [file])).single, isNotEmpty);
      expect(
        (await client.search(
          user,
          CloudSearchQuery(text: 'trip-$now'),
        )).any((f) => f.id == known.id),
        isTrue,
      );
      expect(file.timelineDate?.year, 2020);
      final download = await client.download(user, file);
      final data = BytesBuilder();
      await download.stream.forEach(data.add);
      expect(data.takeBytes(), bytes);
      final album = await client.createAlbum(user, 'Journey $now');
      await client.addToAlbum(user, album, file);
      expect((await client.albumFiles(user, album)).single.id, file.id);
      expect(
        (await client.albums(user)).any((a) => a.name == album.name),
        isTrue,
      );
      await client.setFavorite(user, file, true);
      expect(
        (await client.timeline(
          user,
          const TimelineQuery(favorites: true),
        ))!.days,
        isNotEmpty,
      );
      await client.setFavorite(user, file, false);
      final link = await client.createLink(user, file);
      expect((await client.shares(user, file)).single.url, link.url);
      await client.revokeShare(user, link);
      expect(await client.shares(user, file), isEmpty);
      await client.people(user);
      final bounds = PhotoMapBounds(south: 45, north: 46, west: 9, east: 10);
      expect(await client.mapPosition(user), isNotNull);
      expect(
        await client.mapClusters(user, bounds: bounds, zoom: 8),
        isNotEmpty,
      );
      final places = (await client.timeline(
        user,
        TimelineQuery(mapBounds: [bounds]),
      ))!.days!;
      expect(
        (await client.timeline(
          user,
          TimelineQuery(
            mapBounds: [bounds],
            dayIds: places.map((e) => e.id).toList(),
          ),
        ))!.items!.any((f) => f.id == file.id),
        isTrue,
      );
      await client.delete(user, file);
      final deleted = (await client.trash(
        user,
      )).singleWhere((item) => item.key == file.id);
      await client.restore(user, deleted);
      if (const bool.fromEnvironment('VERIFY_MEDIA')) {
        final clip = File('${root.path}/clip.mp4');
        final made = await Process.run('ffmpeg', [
          '-loglevel',
          'error',
          '-f',
          'lavfi',
          '-i',
          'color=blue:size=48x48:duration=1',
          '-metadata',
          'title=clip-$now',
          '-movflags',
          '+faststart',
          clip.path,
        ]);
        expect(made.exitCode, 0, reason: '${made.stderr}');
        final movie = await client.importMedia(
          user,
          'clip-$now.mp4',
          await clip.length(),
          () => clip.openRead(),
          progress: (_) {},
          check: () {},
        );
        final item = (await indexed(
          movie.id,
        )).items!.singleWhere((f) => f.id == movie.id);
        expect(item.isVideo, isTrue);
        final source = await client.playbackSource(user, item);
        final res = await http.get(
          source.uri,
          headers: {...source.headers, 'Range': 'bytes=0-31'},
        );
        expect(res.statusCode, 206);
        expect(res.bodyBytes, hasLength(32));
      }
      await client.signOut(user);
    },
    skip: password == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
