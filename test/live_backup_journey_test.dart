import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as image;
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/browse_target.dart';
import 'app_test.dart' show MemoryStore;
import 'package:ncloud/core/cloud/cloud_backend.dart' show CloudException;
import 'package:ncloud/core/storage/file_store.dart';
import 'package:ncloud/features/files/library_mutations.dart';
import 'package:ncloud/features/backup/archive/export_metadata.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart'
    show BackupController;
import 'package:ncloud/features/backup/engine/sync_engine.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/backup/state/sync_journal.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/backup_fakes.dart';

// Run only against a disposable Nextcloud fixture on loopback. Each run uses a
// new folder and only deletes test files created in that run.
void main() {
  final password = Platform.environment['NCLOUD_JOURNEY_PASSWORD'];
  test(
    'real Nextcloud: select every photo across album and timeline pages',
    () async {
      final client = NextcloudClient();
      final account = await client.authenticate(
        Uri.parse('http://127.0.0.1:18081'),
        'journey',
        password!,
      );
      final folder = ['Selection-${DateTime.now().microsecondsSinceEpoch}'];
      final app = AppController(store: MemoryStore(), client: client)
        ..account = account.withPhotoRoot(folder)
        ..timelineIndexAvailable = false;
      addTearDown(app.dispose);
      await client.ensureFolder(account, folder);
      final jpg = image.encodeJpg(image.Image(width: 8, height: 8));
      final names = List.generate(211, (i) => 'image-$i.jpg');
      await runConcurrently(names, 3, (name) async {
        await client.uploadNew(
          account,
          [...folder, name],
          Stream.value(jpg),
          jpg.length,
          modified: DateTime.utc(2020),
        );
      });
      for (final target in [const TimelineTarget(), SmartAlbumTarget(folder)]) {
        await app.open(target);
        expect(app.error, isNull);
        final selected = await app.filesForSelection(() => false);
        expect(selected!.map((f) => f.name), unorderedEquals(names));
      }
    },
    skip: password == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
  test(
    'real Nextcloud: delete 63 individual files and refresh Drive',
    () async {
      final client = NextcloudClient();
      final account = await client.authenticate(
        Uri.parse('http://127.0.0.1:18081'),
        'journey',
        password!,
      );
      final folder = ['Delete-${DateTime.now().microsecondsSinceEpoch}'];
      final app = AppController(store: MemoryStore(), client: client)
        ..account = account
        ..target = DriveTarget(folder);
      addTearDown(app.dispose);
      await client.ensureFolder(account, folder);
      final jpg = image.encodeJpg(image.Image(width: 16, height: 16));
      for (var i = 0; i < 63; i++) {
        await client.uploadNew(
          account,
          [...folder, 'Photo ($i).jpg'],
          Stream.value(jpg),
          jpg.length,
        );
      }
      await app.goTo(folder);
      expect(app.items, hasLength(63));
      final watch = Stopwatch()..start();
      final result = await app.organize(app.items, 'delete');
      printOnFailure('${app.completed} deleted in ${watch.elapsed}');
      expect(result, isTrue, reason: app.error);
      expect(app.completed, 63);
      expect(app.busy, isFalse);
      expect(app.items, isEmpty);
      expect((await client.listFolder(account, folder)).children, isEmpty);
    },
    skip: password == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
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
      final library = RemovableDevice(
        await Directory('${root.path}/library').create(),
      );
      final cleanup = BackupController(
        client: client,
        access: library,
        account: () => account,
        journal: SyncJournal(
          path: '${root.path}/cleanup.db',
          factory: databaseFactoryFfi,
        ),
      );
      try {
        await cleanup.load();
        await cleanup.add(
          'Phone',
          DeviceFolder.library(),
          pair.remote,
          wifiOnly: false,
          removeAfterUpload: true,
        );
        final photo = image.encodeJpg(image.Image(width: 17, height: 23));
        library.add('Camera/device.jpg', photo, id: 'device-image');
        await cleanup.run(cleanup.pairs.single);
        expect(cleanup.error, isNull);
        expect(library.prompts, [1]);
        expect(library.entries, isEmpty);
        final backedUp = (await client.listFolder(account, [
          ...pair.remote,
          'Phone',
          'Camera',
        ])).children.single;
        final copy = BytesBuilder();
        await (await client.download(
          account,
          backedUp,
        )).stream.forEach(copy.add);
        expect(copy.takeBytes(), photo);
      } finally {
        await cleanup.journal.close();
        cleanup.dispose();
      }
      final disposable = [...pair.remote, 'delete-test'];
      await client.ensureFolder(account, disposable);
      for (final name in ['a.txt', 'b.txt', 'c.txt']) {
        final bytes = utf8.encode(name);
        await client.uploadNew(
          account,
          [...disposable, name],
          Stream.value(bytes),
          bytes.length,
        );
      }
      final selection = (await client.listFolder(account, disposable)).children;
      expect(selection.map((f) => f.name), ['a.txt', 'b.txt', 'c.txt']);
      // Another client removed the middle selection after it was listed.
      await client.delete(account, selection[1]);
      var completed = 0;
      final mutations = LibraryMutations(
        client: client,
        store: FileStore(),
        resolve: (f) async => f,
        checkSession: () {},
        onCompleted: () => completed++,
      );
      await expectLater(
        mutations.run(selection, 'delete', account: account),
        throwsA(
          isA<CloudException>().having(
            (e) => e.statusCode,
            'status',
            anyOf(404, 412),
          ),
        ),
      );
      expect(completed, 2);
      expect((await client.listFolder(account, disposable)).children, isEmpty);
      // Upload a photo today without setting mtime. The timeline should use
      // the date Nextcloud Photos extracted from the original EXIF instead.
      final old = image.Image(width: 19, height: 12);
      old.exif.exifIfd[0x9003] = image.IfdValueAscii('2011:06:15 12:00:00');
      final oldBytes = image.encodeJpg(old);
      await client.uploadNew(
        account,
        [...pair.remote, 'old.jpg'],
        Stream.value(oldBytes),
        oldBytes.length,
      );
      final oldPhoto = (await client.searchPage(
        account,
        path: pair.remote,
      )).files.singleWhere((file) => file.name == 'old.jpg');
      expect(oldPhoto.modified!.year, DateTime.now().year);
      expect(oldPhoto.timelineDate?.year, 2011);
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

      final imports = BackupController(
        client: client,
        account: () => account,
        access: device,
        importBase: root,
        journal: SyncJournal(
          path: '${root.path}/imports.db',
          factory: databaseFactoryFfi,
        ),
      );
      await imports.load();
      try {
        const pngName = 'IMG_20261213_120000.png';
        final png = image.encodePng(image.Image(width: 8, height: 8));
        final clock = DateTime.utc(2014, 2, 3, 12);
        final dateJson = utf8.encode(
          jsonEncode({
            'photoTakenTime': {
              'timestamp': '${clock.millisecondsSinceEpoch ~/ 1000}',
            },
          }),
        );
        final input = Archive()
          ..addFile(ArchiveFile(pngName, png.length, png))
          ..addFile(ArchiveFile('$pngName.json', dateJson.length, dateJson));
        final export = File('${root.path}/dates.zip')
          ..writeAsBytesSync(ZipEncoder().encode(input));
        final dates = await imports.prepareExport(ExportKind.googlePhotos, [
          export.path,
        ], destination: disposable);
        await imports.run(dates);
        final records = (await client.searchPage(
          account,
          path: disposable,
        )).files;
        expect(records.single.modified, clock);
        final checked = await imports.checkImportDates(dates);
        expect(checked.checked, 1);
        if (records.single.taken?.year == 2026) {
          expect(
            checked.rows.single,
            contains('Nextcloud Photos date differs'),
          );
        }
        expect(
          (await imports.restoreImportDates(
            account,
            records,
          )).single.timelineDate,
          clock,
        );
        // The same name and image, exported today, with and without Google's
        // supplemental record. Only the sidecar supplies a camera date.
        const filename = '2013-12-15.jpg';
        final untagged = image.encodeJpg(image.Image(width: 24, height: 20));
        final original = DateTime.utc(2013, 12, 15, 12, 26, 25);
        final now = DateTime.now().toUtc();
        for (final hasSidecar in [true, false]) {
          final destination = [...pair.remote, 'sidecar-$hasSidecar'];
          await client.ensureFolder(account, destination);
          final source = Archive()
            ..addFile(
              ArchiveFile(filename, untagged.length, untagged)
                ..lastModTime = now.millisecondsSinceEpoch ~/ 1000,
            );
          if (hasSidecar) {
            final info = utf8.encode(
              jsonEncode({
                'title': '2013-12-15',
                'photoTakenTime': {'timestamp': '1387110385'},
                'creationTime': {'timestamp': '1387110385'},
                'geoData': {'latitude': 0.0, 'longitude': 0.0},
              }),
            );
            source.addFile(
              ArchiveFile(
                '2013-12-15.supplemental-metadata.json',
                info.length,
                info,
              ),
            );
          }
          final zip = File('${root.path}/sidecar-$hasSidecar.zip')
            ..writeAsBytesSync(ZipEncoder().encode(source));
          final rule = await imports.prepareExport(ExportKind.googlePhotos, [
            zip.path,
          ], destination: destination);
          await imports.run(rule);
          final file = (await client.searchPage(
            account,
            path: destination,
          )).files.single;
          final expected = hasSidecar ? original : now;
          if (hasSidecar) {
            final downloaded = BytesBuilder();
            await (await client.download(
              account,
              file,
            )).stream.forEach(downloaded.add);
            final tags = image.decodeJpgExif(downloaded.takeBytes())!;
            expect(tags.exifIfd[0x9003].toString(), '2013:12:15 12:26:25');
          }
          expect(
            file.modified!.difference(expected).inSeconds.abs(),
            lessThan(3),
          );
          expect(
            file.timelineDate!.difference(expected).inSeconds.abs(),
            lessThan(3),
          );
          final report = await imports.checkImportDates(rule);
          expect(
            (hasSidecar ? report.matching : report.rows).single,
            contains(filename),
          );
        }
        for (final kind in ExportKind.values) {
          final name = '${pair.remote.single}-${kind.name}.jpg';
          // Both imports share a destination. Use different images so the
          // folder engine doesn't recognize the second as a renamed copy.
          final photo = image.encodeJpg(
            image.Image(width: 12 + kind.index, height: 8),
          );
          final google = kind == ExportKind.googlePhotos;
          final path = google
              ? 'Takeout/Google Photos/Photos from 2023/$name'
              : 'memories/2023/$name';
          final metadata = utf8.encode(
            jsonEncode(
              google
                  ? {
                      'photoTakenTime': {'timestamp': '1700000000'},
                      'geoData': {'latitude': 48.5, 'longitude': -123.25},
                    }
                  : {
                      'Saved Media': [
                        {
                          'Filename': name,
                          'Date': '2023-11-14 22:13:20 UTC',
                          'Location': 'Latitude, Longitude: 48.5, -123.25',
                        },
                      ],
                    },
            ),
          );
          final archive = Archive()
            ..addFile(ArchiveFile(path, photo.length, photo))
            ..addFile(
              ArchiveFile(
                google ? '$path.json' : 'json/memories_history.json',
                metadata.length,
                metadata,
              ),
            );
          final source = File('${root.path}/${kind.name}.zip')
            ..writeAsBytesSync(ZipEncoder().encode(archive));
          final rule = await imports.prepareExport(kind, [
            source.path,
          ], destination: pair.remote);
          expect(rule.cloudRoot, pair.remote);
          expect((await imports.preview(rule)).toUpload, 1);
          await imports.run(rule);
          expect(imports.error, isNull);
          final uploaded = (await client.listFolder(
            account,
            rule.cloudRoot,
          )).children.singleWhere((f) => f.name == name);
          expect(uploaded.modified!.millisecondsSinceEpoch, 1700000000000);
          expect(uploaded.timelineDate!.toUtc().year, 2023);
          final data = BytesBuilder();
          await (await client.download(
            account,
            uploaded,
          )).stream.forEach(data.add);
          final tags = image.decodeJpgExif(data.takeBytes())!;
          expect(tags.exifIfd[0x9003].toString(), '2023:11:14 22:13:20');
          expect(tags.gpsIfd.gpsLongitudeRef, 'W');
          expect(tags.gpsIfd[2]!.toDouble(1), 30);
          final finished = imports.results[rule.id]!['finished'];
          await imports.runAll();
          expect(imports.results[rule.id]!['finished'], finished);
        }
      } finally {
        await imports.journal.close();
        imports.dispose();
      }
    },
    skip: password == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
