import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/engine/sync_engine.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/backup/state/sync_journal.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/backup_fakes.dart';

// Run only against a disposable Nextcloud fixture on loopback. Each run uses a
// new folder so it never needs to delete or replace any server files.
void main() {
  final password = Platform.environment['NCLOUD_JOURNEY_PASSWORD'];
  test(
    'real Nextcloud: reinstall, interrupted verification, chunked upload and repeat',
    () async {
      sqfliteFfiInit();
      final client = NextcloudClient(chunkBytes: 6 * 1024 * 1024);
      addTearDown(client.close);
      final account = await client.authenticate(
        Uri.parse('http://127.0.0.1:18081'),
        'journey',
        password!,
      );
      final root = await Directory.systemTemp.createTemp('journey');
      addTearDown(() => root.delete(recursive: true));
      final device = FakeDevice(await Directory('${root.path}/stage').create());
      final pair = FolderPair(
        id: 'camera',
        account: syncAccount(account),
        name: 'Camera',
        folder: const DeviceFolder('id', 'Camera', 'id'),
        remote: ['Journey-${DateTime.now().microsecondsSinceEpoch}'],
        wifiOnly: false,
      );
      await client.ensureFolder(account, pair.remote);
      Future<SyncProgress> run(
        String database, {
        bool interrupt = false,
        bool trustMetadata = false,
      }) async {
        final journal = SyncJournal(
          path: '${root.path}/$database.db',
          factory: databaseFactoryFfi,
        );
        final p = SyncProgress();
        try {
          final engine = SyncEngine(
            client: client,
            access: device,
            journal: journal,
            progress: p,
            check: (_) {
              if (interrupt && p.cloudChecked >= 7) throw SyncStopped();
            },
            onChanged: () {},
            resumableFrom: 6 * 1024 * 1024,
          );
          await engine.run(
            account,
            trustMetadata
                ? FolderPair.fromJson({...pair.toJson(), 'trustNameSize': true})
                : pair,
          );
          expect(p.problems, 0);
          return p;
        } finally {
          await journal.close();
        }
      }

      for (var i = 0; i < 12; i++) {
        device.add('image$i.jpg', [1, 2, 3, i]);
      }
      expect((await run('original')).transferred, 12);
      final before = device.exports;
      final trusted = await run('metadata', trustMetadata: true);
      expect(trusted.recognised, 12);
      expect(
        device.exports,
        before,
        reason:
            'the folder listing should verify matching metadata without exporting any originals',
      );
      await expectLater(
        run('fresh', interrupt: true),
        throwsA(isA<SyncStopped>()),
      );
      final video = Uint8List(13 * 1024 * 1024)..last = 42;
      device.add('movie.mp4', video);
      final recovered = await run('fresh');
      // Checks in flight when pause was requested may already have committed.
      expect(recovered.alreadyBackedUp, inInclusiveRange(7, 9));
      expect(recovered.alreadyBackedUp + recovered.recognised, 12);
      expect(recovered.transferred, 1);
      final files = (await client.listFolder(account, pair.cloudRoot)).children;
      expect(files, hasLength(13));
      final usage = await client.storageUsage(account);
      expect(usage.used, greaterThanOrEqualTo(video.length));
      final album = await client.createAlbum(account, pair.remote.single);
      final photo = files.firstWhere((file) => file.name == 'image0.jpg');
      await client.addToAlbum(account, album, photo);
      expect(
        (await client.albums(
          account,
        )).singleWhere((a) => a.name == album.name).count,
        1,
      );
      expect(await client.albumFiles(account, album), hasLength(1));
      expect(
        (await client.listFolder(account, pair.cloudRoot)).children,
        hasLength(13),
      );
      final saved = await client.download(
        account,
        files.singleWhere((f) => f.name == 'movie.mp4'),
      );
      final received = BytesBuilder();
      await saved.stream.forEach(received.add);
      expect(sha1Of(received.takeBytes()), sha1Of(video));
      expect((await run('fresh')).alreadyBackedUp, 13);
    },
    skip: password == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
