import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/engine/backup_preview.dart';
import 'package:ncloud/features/backup/engine/sync_engine.dart';
import 'package:ncloud/features/backup/model/backup_state.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/features/backup/state/sync_journal.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../../nextcloud_client_test.dart' show account;
import '../../../support/backup_fakes.dart';

void main() {
  sqfliteFfiInit();
  late Directory root;
  late FakeServer server;
  late FakeDevice device;
  late SyncJournal journal;
  late SyncProgress progress;
  late int changes;
  late List<Duration> pauses;
  var stopAfter = -1;
  var now = DateTime(2025);

  FolderPair pair({int concurrency = 1, bool trustNameSize = false}) =>
      FolderPair(
        id: 'p',
        account: 'a|b',
        name: 'Camera',
        folder: const DeviceFolder('t', 'Camera', 'camera'),
        remote: const ['Backup'],
        wifiOnly: false,
        trustNameSize: trustNameSize,
        uploadConcurrency: concurrency,
      );

  SyncEngine engine() => SyncEngine(
    client: server,
    access: device,
    journal: journal,
    progress: progress,
    check: (_) {
      if (stopAfter >= 0 && server.uploads >= stopAfter) throw SyncStopped();
    },
    onChanged: () => changes++,
    clock: () => now = now.add(const Duration(milliseconds: 1)),
    pause: (duration) async => pauses.add(duration),
  );

  Future<void> run({int concurrency = 1, bool trustNameSize = false}) async {
    progress.reset();
    await engine().run(
      account,
      pair(concurrency: concurrency, trustNameSize: trustNameSize),
    );
  }

  /// 32 bytes that are different for every i, since identical content is
  /// (rightly) recognised as a copy.
  List<int> bytes(int i) => [
    i & 255,
    (i >> 8) & 255,
    (i >> 16) & 255,
    ...List.filled(29, 7),
  ];

  setUp(() async {
    root = await Directory.systemTemp.createTemp('engine');
    await Directory('${root.path}/stage').create();
    server = FakeServer();
    device = FakeDevice(Directory('${root.path}/stage'));
    journal = SyncJournal(
      path: '${root.path}/j.db',
      factory: databaseFactoryFfi,
    );
    progress = SyncProgress();
    changes = 0;
    pauses = [];
    stopAfter = -1;
  });
  tearDown(() async {
    await journal.close();
    await root.delete(recursive: true);
  });

  group('a very large folder', () {
    test(
      'a fresh install reconciles ten thousand existing photos without uploading',
      () async {
        for (var i = 0; i < 10000; i++) {
          final data = bytes(i);
          device.add('img$i.jpg', data);
          server.put('Backup/Camera/img$i.jpg', data, sha1: sha1Of(data));
        }
        await SyncEngine(
          client: server,
          access: _KnownChecksums(device),
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          maxUploads: 4,
        ).run(account, pair());
        expect(progress.recognised, 10000);
        expect(server.checksumListings, 1);
        expect(server.uploads, 0);
        expect(device.staging.listSync(), isEmpty);
        await run();
        expect(progress.alreadyBackedUp, 10000);
        expect(device.exports, 10000);
      },
      timeout: const Timeout(Duration(minutes: 3)),
      skip: !const bool.fromEnvironment('LARGE_LIBRARY'),
    );

    test('costs the server nothing per file', () async {
      for (var i = 0; i < 1500; i++) {
        device.add('IMG_$i.jpg', bytes(i), modified: 1700000000000 + i);
      }
      await run(concurrency: 3);
      expect(server.uploads, 1500);
      // The server is never asked to list, however big the folder is.
      expect(server.listings, 0);
      expect(server.entriesListed, 0);
      // One check for the destination and one for the folder, not one per file.
      expect(server.stats, lessThan(10));
      expect(server.folderRequests, lessThan(4));
      expect(progress.transferred, 1500);
      expect(progress.found, 1500);
      expect(device.discards, 1500);
      expect(
        (await journal.receiptsFor('p', [
          for (var i = 0; i < 1500; i++) ['IMG_$i.jpg'],
        ])).length,
        1500,
      );
    });

    test('a repeat run does no server work and no exports', () async {
      for (var i = 0; i < 600; i++) {
        device.add('IMG_$i.jpg', bytes(i));
      }
      await run();
      server.stats = 0;
      final exports = device.exports;
      final uploads = server.uploads;
      await run();
      expect(server.uploads, uploads);
      expect(device.exports, exports);
      expect(server.listings, 0);
      expect(server.stats, lessThan(3));
      expect(progress.alreadyBackedUp, 600);
      expect(progress.toUpload, 0);
    });

    test('progress updates are throttled, not one per file', () async {
      for (var i = 0; i < 800; i++) {
        device.add('IMG_$i.jpg', bytes(i));
      }
      await run();
      expect(changes, lessThan(80));
    });
  });

  group('what is sent', () {
    test(
      'carries the fingerprint and modification time, and records both',
      () async {
        device.add('a.jpg', bytes(7), modified: 1700000123000);
        await run();
        final sent = server.uploadLog.single;
        expect(sent.sha1, sha1Of(bytes(7)));
        expect(
          sent.modified,
          DateTime.fromMillisecondsSinceEpoch(1700000123000),
        );
        final receipt = (await journal.receiptsFor('p', [
          ['a.jpg'],
        ])).values.single;
        expect(receipt.fingerprint, sha1Of(bytes(7)));
        expect(receipt.size, 32);
        expect(
          receipt.targetVersion,
          startsWith(server.files['Backup/Camera/a.jpg']!.etag),
        );
      },
    );

    test('newest files go first', () async {
      device.add('old.jpg', bytes(1), modified: 1000);
      device.add('new.jpg', bytes(2), modified: 3000);
      device.add('mid.jpg', bytes(3), modified: 2000);
      await run();
      expect(server.uploadLog.map((u) => u.path.last), [
        'new.jpg',
        'mid.jpg',
        'old.jpg',
      ]);
    });

    test('an empty folder still creates the destination', () async {
      await run();
      expect(server.folders, contains('Backup/Camera'));
      expect(server.uploads, 0);
    });
  });

  group('a file already on the server', () {
    test(
      'metadata matches hash once locally and reuse the listed server checksums',
      () async {
        final modified = DateTime.fromMillisecondsSinceEpoch(1700000000000);
        for (var i = 0; i < 120; i++) {
          final data = bytes(i);
          device.add('image$i.jpg', data);
          server.put(
            'Backup/Camera/image$i.jpg',
            data,
            modified: modified,
            sha1: sha1Of(data),
          );
        }
        await run(concurrency: 8, trustNameSize: true);
        expect(progress.recognised, 120);
        expect(server.checksumListings, 1);
        expect(server.stats, 1, reason: 'only the destination folder itself');
        expect(device.exports, 120);
        expect(server.downloads, 0);
        expect(server.uploads, 0);
        final receipt = await journal.receipt('p', 'local', ['image0.jpg']);
        expect(receipt?['fingerprint'], sha1Of(bytes(0)));
        expect(receipt?['verified_revision'], isNotNull);
        await run(concurrency: 8);
        expect(progress.recognised, 0);
        expect(device.exports, 120);
        expect(
          server.stats,
          2,
          reason: 'strict mode reuses the listed checksums and revisions',
        );
        expect(server.downloads, 0);
        expect(server.uploads, 0);
      },
    );

    test(
      'incomplete metadata, a changed date or a different folder cannot close a file on name alone',
      () async {
        for (final (index, name) in [
          'old.jpg',
          'undated.jpg',
          'elsewhere.jpg',
          'new.jpg',
        ].indexed) {
          device.add(name, bytes(index));
        }
        server.put(
          'Backup/Camera/old.jpg',
          bytes(123),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000002000),
        );
        server.put('Backup/Camera/undated.jpg', bytes(124));
        server.put(
          'Backup/Camera/nested/elsewhere.jpg',
          bytes(125),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await run(trustNameSize: true);
        expect(device.exports, greaterThanOrEqualTo(4));
        expect(progress.transferred, 4);
        expect(progress.recognised, 0);
        expect(server.files['Backup/Camera/old.jpg']!.bytes, bytes(123));
      },
    );

    test('missing listing ETag falls back to a file check', () async {
      final data = bytes(52);
      device.add('a.jpg', data);
      server.omitListingRevisions = true;
      server.put(
        'Backup/Camera/a.jpg',
        data,
        modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      await run(trustNameSize: true);
      expect(server.stats, 2);
      expect(server.downloads, 1);
      expect(progress.recognised, 1);
    });
    test(
      'cloud verification overlaps reads, shares one listing and waits before upload',
      () async {
        for (var i = 0; i < 20; i++) {
          device.add('photo$i.jpg', bytes(i));
          server.put('Backup/Camera/photo$i.jpg', bytes(i));
        }
        device.add('new.jpg', [42]);
        var reading = 0, peak = 0;
        final release = Completer<void>();
        server.beforeDownload = () async {
          reading++;
          if (reading > peak) peak = reading;
          if (reading >= 2 && !release.isCompleted) release.complete();
          await release.future.timeout(const Duration(seconds: 3));
          reading--;
        };
        int? checkedAtUpload;
        server.beforeUpload = (_, _) {
          checkedAtUpload = progress.cloudChecked;
        };
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          maxUploads: 8,
        ).run(account, pair());
        expect(peak, inInclusiveRange(2, 4));
        expect(server.checksumListings, 1);
        expect(
          server.stats,
          1,
          reason: 'no per-file PROPFIND before content checks',
        );
        expect(checkedAtUpload, 21);
        expect(progress.recognised, 20);
        expect(server.uploads, 1);
        expect(device.staging.listSync(), isEmpty);
      },
    );
    test(
      'an interrupted existing-folder scan continues past seven files',
      () async {
        for (var i = 0; i < 16; i++) {
          device.add('photo$i.jpg', bytes(i));
          if (i.isEven) server.put('Backup/Camera/photo$i.jpg', bytes(i));
        }
        await expectLater(
          SyncEngine(
            client: server,
            access: device,
            journal: journal,
            progress: progress,
            check: (_) {
              if (progress.cloudChecked == 7) throw SyncStopped();
            },
            onChanged: () {},
            stagedBudget: 32,
          ).run(account, pair()),
          throwsA(isA<SyncStopped>()),
        );
        expect(progress.recognised, greaterThan(0));
        expect(device.staging.listSync(), isEmpty);
        expect(progress.active, isEmpty);
        final confirmed = progress.recognised;
        await run();
        expect(progress.alreadyBackedUp, confirmed);
        expect(progress.cloudChecked, 16 - confirmed);
        expect(progress.recognised + confirmed, 8);
        expect(progress.transferred, 8);
        expect(server.files, hasLength(16));
        expect(device.staging.listSync(), isEmpty);
      },
    );

    test('the same content is recognised, not uploaded twice', () async {
      device.add('a.jpg', bytes(5));
      server.put('Backup/Camera/a.jpg', bytes(5), sha1: sha1Of(bytes(5)));
      await run();
      expect(server.uploads, 0);
      expect(progress.recognised, 1);
      expect(progress.transferred, 0);
      expect(
        (await journal.receiptsFor('p', [
          ['a.jpg'],
        ])),
        isNotEmpty,
      );
      // And the next run has nothing to do.
      await run();
      expect(progress.alreadyBackedUp, 1);
    });

    test('a listed copy is confirmed before any bytes are sent', () async {
      device.add('a.jpg', bytes(5));
      server.put('Backup/Camera/a.jpg', bytes(5), sha1: sha1Of(bytes(5)));
      await run();
      expect(server.uploadLog, isEmpty);
      expect(progress.transferred, 0);
      expect(progress.recognised, 1);
    });

    test(
      'an identical cloud copy with no stored checksum is not uploaded again',
      () async {
        device.add('a.jpg', bytes(5));
        server.put('Backup/Camera/a.jpg', bytes(5));
        await run();
        expect(
          server.uploadLog,
          isEmpty,
          reason: 'web-uploaded copy was re-sent',
        );
        expect(
          server.files.keys.where((n) => n.contains('ncloud device')),
          isEmpty,
        );
      },
    );

    test(
      'an identical copy with a different name in the folder is not uploaded again',
      () async {
        device.add('IMG_1.jpg', bytes(5));
        server.put(
          'Backup/Camera/seed-1.jpg',
          bytes(5),
          sha1: sha1Of(bytes(5)),
        );
        await run();
        expect(
          server.uploadLog,
          isEmpty,
          reason: 'same photo under another name was re-sent',
        );
      },
    );

    test(
      'an identical copy with a different name and no stored checksum is confirmed by download',
      () async {
        device.add('IMG_1.jpg', bytes(5));
        server.put('Backup/Camera/seed-1.jpg', bytes(5));
        await run();
        expect(server.uploadLog, isEmpty, reason: 'unhashed twin was re-sent');
        expect(progress.recognised, 1);
      },
    );

    test(
      'cloud matches and uploads count exactly once throughout a run',
      () async {
        device.add('existing.jpg', bytes(5));
        device.add('new.jpg', bytes(6));
        server.put('Backup/Camera/existing.jpg', bytes(5));
        final fractions = <double>[];
        var clock = DateTime(2025);
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () => fractions.add(progress.fraction ?? 0),
          clock: () => clock = clock.add(const Duration(seconds: 1)),
        ).run(account, pair(concurrency: 1));
        expect(progress.active, isEmpty);
        expect(progress.toUpload, 2);
        expect(progress.settled, 2);
        expect(progress.bytesDone, progress.bytesTotal);
        expect(fractions, orderedEquals([...fractions]..sort()));
        expect(progress.fraction, 1);
      },
    );

    test(
      'a same-name copy with no stored checksum is not sent again',
      () async {
        device.add('a.jpg', bytes(5));
        server.put('Backup/Camera/a.jpg', bytes(5));
        final attempts = <String>[];
        server.beforeUpload = (path, attempt) async =>
            attempts.add(path.join('/'));
        await run();
        expect(
          attempts,
          isEmpty,
          reason: 'the bytes were sent before the server said it had them',
        );
      },
    );

    test(
      'missing server hash saves a local hash but cannot prove a duplicate',
      () async {
        device.add('a.jpg', bytes(5));
        server.put(
          'Backup/Camera/a.jpg',
          bytes(5),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await run(trustNameSize: true);
        expect(server.uploadLog, isEmpty);
        expect(server.downloads, 0);
        expect(progress.recognised, 1);
        final receipt = await journal.receipt('p', 'local', ['a.jpg']);
        expect(receipt?['fingerprint'], sha1Of(bytes(5)));
        expect(receipt?['verified_revision'], isNotNull);
        expect(receipt?['target_version'], startsWith('metadata:'));
        device.add('copy.jpg', bytes(5));
        await run(trustNameSize: true);
        expect(
          server.downloads,
          1,
          reason: 'a local hash cannot prove a server copy',
        );
      },
    );

    test(
      'same name, size and date never override conflicting checksums',
      () async {
        device.add('a.jpg', bytes(5));
        server.put(
          'Backup/Camera/a.jpg',
          bytes(6),
          sha1: sha1Of(bytes(6)),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await run(trustNameSize: true);
        expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(6));
        expect(
          server.files[server.uploadLog.single.path.join('/')]!.bytes,
          bytes(5),
        );
        expect(server.downloads, 0);
      },
    );

    test(
      'by default a same-name copy is confirmed by reading it, not by its name',
      () async {
        device.add('a.jpg', bytes(5));
        server.put(
          'Backup/Camera/a.jpg',
          bytes(5),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await run();
        expect(server.uploadLog, isEmpty);
        expect(server.downloads, greaterThan(0));
      },
    );

    test('different content is kept beside it, never overwritten', () async {
      device.add('a.jpg', bytes(5));
      server.put('Backup/Camera/a.jpg', bytes(9), sha1: sha1Of(bytes(9)));
      await run();
      expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(9));
      final copy = server.files.keys.singleWhere(
        (n) => n.contains('ncloud device'),
      );
      expect(server.files[copy]!.bytes, bytes(5));
      expect(progress.conflicts, 1);
    });

    test('the same size but no stored fingerprint is not trusted', () async {
      device.add('a.jpg', bytes(5));
      server.put('Backup/Camera/a.jpg', bytes(6));
      await run();
      expect(
        server.files.keys.where((n) => n.contains('ncloud device')),
        hasLength(1),
      );
    });
  });

  group('when something goes wrong', () {
    test('one bad file is recorded and the rest carry on', () async {
      for (var i = 0; i < 5; i++) {
        device.add('f$i.jpg', bytes(i), modified: 1000 + i);
      }
      device.beforeExport = (name) {
        if (name == 'f2.jpg') {
          throw const FormatException('Cannot read this file.');
        }
      };
      await run();
      expect(server.uploads, 4);
      expect(progress.failed, 1);
      expect(progress.transferred, 4);
      final failure = (await journal.failures('p')).single;
      expect(failure.path, ['f2.jpg']);
      expect(failure.message, 'Cannot read this file.');
      expect(device.staging.listSync(), isEmpty);
    });

    test('a failed file is tried again and its failure cleared', () async {
      device.add('a.jpg', bytes(1));
      var broken = true;
      device.beforeExport = (_) {
        if (broken) throw const FormatException('Cannot read this file.');
      };
      await run();
      expect(await journal.failureCount('p'), 1);
      broken = false;
      await run();
      expect(server.uploads, 1);
      expect(await journal.failureCount('p'), 0);
    });

    test(
      'a file that keeps failing stops being retried until the user retries',
      () async {
        device.add('a.jpg', bytes(1));
        device.beforeExport = (_) =>
            throw const FormatException('Cannot read this file.');
        for (var i = 0; i < 5; i++) {
          await run();
        }
        final exports = device.exports;
        await run();
        expect(device.exports, exports, reason: 'blocked, so not even read');
        expect(progress.blocked, 1);
        expect(progress.problems, 1);
        await journal.resetFailures('p');
        await run();
        expect(device.exports, greaterThan(exports));
      },
    );

    test('a changed file gets a fresh start', () async {
      device.add('a.jpg', bytes(1), modified: 1000);
      device.beforeExport = (_) =>
          throw const FormatException('Cannot read this file.');
      for (var i = 0; i < 6; i++) {
        await run();
      }
      device.beforeExport = null;
      device.add('a.jpg', bytes(2), modified: 2000);
      await run();
      expect(server.uploads, 1);
    });

    test(
      'temporary failures are retried after a pause, then succeed',
      () async {
        device.add('a.jpg', bytes(1));
        server.beforeUpload = (path, attempt) {
          if (attempt <= 2) {
            throw const CloudException(
              'Server busy',
              statusCode: 503,
              retryable: true,
            );
          }
        };
        await run();
        expect(server.uploads, 1);
        expect(progress.failed, 0);
        // Two retries, with growing pauses; they are split into short steps.
        expect(
          pauses.fold(Duration.zero, (a, b) => a + b),
          greaterThan(const Duration(seconds: 6)),
        );
      },
    );

    test(
      'a connection that stays down stops the run, and resumes later',
      () async {
        for (var i = 0; i < 6; i++) {
          device.add('f$i.jpg', bytes(i), modified: 1000 + i);
        }
        server.beforeUpload = (path, attempt) =>
            throw const SocketException('unreachable');
        await expectLater(
          run(),
          throwsA(
            isA<CloudException>().having(
              (e) => e.message,
              'message',
              contains('connection to your server was lost'),
            ),
          ),
        );
        // It gave up after two files, not six, and nothing was lost.
        expect(await journal.failureCount('p'), 2);
        server.beforeUpload = null;
        await run();
        expect(server.uploads, 6);
      },
    );

    test('an expired sign-in stops at once and keeps what was done', () async {
      for (var i = 0; i < 6; i++) {
        device.add('f$i.jpg', bytes(i), modified: 1000 + (5 - i));
      }
      server.beforeUpload = (path, attempt) {
        if (server.uploads >= 3) {
          throw const CloudException('Sign-in expired', statusCode: 401);
        }
      };
      await expectLater(run(), throwsA(isA<CloudException>()));
      expect(server.uploads, 3);
      expect(
        (await journal.receiptsFor('p', [
          for (var i = 0; i < 6; i++) ['f$i.jpg'],
        ])).length,
        3,
        reason: 'receipts for finished uploads are saved',
      );
      expect(await journal.failureCount('p'), 0);
    });

    test('a full server stops the run', () async {
      device.add('a.jpg', bytes(1));
      device.add('b.jpg', bytes(2));
      server.beforeUpload = (path, attempt) =>
          throw const CloudException('Full', statusCode: 507);
      await expectLater(run(), throwsA(isA<CloudException>()));
      expect(progress.failed, 0, reason: 'not blamed on a file');
    });

    test('many failures in a row stop the run with a clear reason', () async {
      for (var i = 0; i < 25; i++) {
        device.add('f$i.jpg', bytes(i), modified: 1000 + i);
      }
      device.beforeExport = (_) =>
          throw const FormatException('Cannot read this file.');
      await expectLater(
        run(),
        throwsA(
          isA<CloudException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('10 files in a row'),
              contains('Cannot read this file.'),
            ),
          ),
        ),
      );
      expect(progress.failed, 10);
    });

    test('a stop request keeps the receipts of what finished', () async {
      for (var i = 0; i < 20; i++) {
        device.add('f$i.jpg', bytes(i), modified: 1000 + i);
      }
      stopAfter = 7;
      await expectLater(run(), throwsA(isA<SyncStopped>()));
      expect(server.uploads, 7);
      expect(
        (await journal.receiptsFor('p', [
          for (var i = 0; i < 20; i++) ['f$i.jpg'],
        ])).length,
        7,
      );
      stopAfter = -1;
      await run();
      expect(server.uploads, 20);
      expect(server.files.length, 20, reason: 'nothing was uploaded twice');
    });

    test(
      'Wi-Fi is required when asked for, and checked once per run',
      () async {
        device.add('a.jpg', bytes(1));
        device.wifi = false;
        final wifiOnly = FolderPair(
          id: 'p',
          account: 'a|b',
          name: 'Camera',
          folder: const DeviceFolder('t', 'Camera', 'camera'),
          remote: const ['Backup'],
        );
        progress.reset();
        await expectLater(
          engine().run(account, wifiOnly),
          throwsA(isA<FormatException>()),
        );
        expect(server.uploads, 0);
      },
    );
  });

  group('a photo that moved or was copied on the device', () {
    Future<void> firstBackup() async {
      device.add('a.jpg', bytes(5));
      await run();
      expect(server.uploads, 1);
    }

    test('moves on the server instead of uploading again', () async {
      await firstBackup();
      device.entries.remove('a.jpg');
      device.contents.remove('a.jpg');
      device.add('b.jpg', bytes(5));
      await run();
      expect(server.uploads, 1, reason: 'no second upload');
      expect(server.moves, 1);
      expect(server.files.keys.where((n) => n.startsWith('Backup/Camera/')), [
        'Backup/Camera/b.jpg',
      ]);
      expect(progress.moved, 1);
      // The server gave the moved file a new revision, and the receipt says so.
      final moved = server.files['Backup/Camera/b.jpg']!;
      expect(
        (await journal.receiptsFor('p', [
          ['b.jpg'],
        ])).values.single.targetVersion,
        '${moved.etag}|${moved.size}',
      );
      // The receipt followed the file, and the old one is gone.
      final receipts = await journal.receiptsFor('p', [
        ['a.jpg'],
        ['b.jpg'],
      ]);
      expect(receipts.keys, ['["b.jpg"]']);
      expect(receipts.values.single.target, ['b.jpg']);
      // And nothing more happens next time.
      await run();
      expect(server.moves, 1);
      expect(progress.alreadyBackedUp, 1);
    });

    test('a copy is recorded against the same server file', () async {
      await firstBackup();
      device.add('copy.jpg', bytes(5));
      await run();
      expect(server.uploads, 1);
      expect(server.moves, 0);
      expect(progress.recognised, 1);
      final copy = (await journal.receiptsFor('p', [
        ['copy.jpg'],
      ])).values.single;
      expect(copy.target, ['a.jpg']);
      expect(server.files.keys, contains('Backup/Camera/a.jpg'));
    });

    test('identical new files in one run are uploaded once', () async {
      device.add('one.jpg', bytes(9), modified: 2000);
      device.add('two.jpg', bytes(9), modified: 1000);
      await run();
      expect(server.uploads, 1);
      expect(progress.recognised, 1);
      expect(
        (await journal.receiptsFor('p', [
          ['one.jpg'],
          ['two.jpg'],
        ])).length,
        2,
      );
    });

    test(
      'a server copy that changed is left alone and the file uploaded',
      () async {
        await firstBackup();
        server.put('Backup/Camera/a.jpg', bytes(77), sha1: sha1Of(bytes(77)));
        device.entries.remove('a.jpg');
        device.contents.remove('a.jpg');
        device.add('b.jpg', bytes(5));
        await run();
        expect(server.moves, 0);
        expect(server.uploads, 2);
        expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(77));
        expect(server.files['Backup/Camera/b.jpg']!.bytes, bytes(5));
      },
    );

    test('an occupied destination is never overwritten', () async {
      await firstBackup();
      server.put('Backup/Camera/b.jpg', bytes(88), sha1: sha1Of(bytes(88)));
      device.entries.remove('a.jpg');
      device.contents.remove('a.jpg');
      device.add('b.jpg', bytes(5));
      await run();
      expect(server.moves, 0);
      expect(server.files['Backup/Camera/b.jpg']!.bytes, bytes(88));
      // The same photo is already in the folder as a.jpg, so it is not copied.
      expect(
        server.files.keys.where((n) => n.contains('ncloud device')),
        isEmpty,
      );
      expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(5));
    });

    test(
      'a file removed from the server is uploaded again at its new place',
      () async {
        await firstBackup();
        server.files.remove('Backup/Camera/a.jpg');
        device.entries.remove('a.jpg');
        device.contents.remove('a.jpg');
        device.add('b.jpg', bytes(5));
        await run();
        expect(server.moves, 0);
        expect(server.files.keys, contains('Backup/Camera/b.jpg'));
      },
    );

    test(
      'a backup made before fingerprints existed confirms a move by download',
      () async {
        await journal.confirm(
          'p',
          ['a.jpg'],
          '32|1700000000000',
          ['a.jpg'],
          '"1"|32',
        );
        server.put('Backup/Camera/a.jpg', bytes(5));
        device.add('b.jpg', bytes(5));
        await run();
        expect(server.moves, 0);
        // The same bytes are confirmed by download, so nothing is sent again.
        expect(server.uploads, 0);
      },
    );
  });

  group('speed', () {
    Future<int> mostAtOnce(FolderPair value) async {
      var now = 0, most = 0;
      server.beforeUpload = (path, attempt) async {
        most = ++now > most ? now : most;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        now--;
      };
      for (var i = 0; i < 9; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      await SyncEngine(
        client: server,
        access: device,
        journal: journal,
        progress: progress,
        check: (_) {},
        onChanged: () {},
      ).run(account, value);
      return most;
    }

    test('a new backup sends three files at once', () async {
      final fresh = FolderPair(
        id: 'p',
        account: 'a|b',
        name: 'Camera',
        folder: const DeviceFolder('t', 'Camera', 'camera'),
        remote: const ['Backup'],
        wifiOnly: false,
      );
      expect(fresh.uploadConcurrency, 3);
      expect(await mostAtOnce(fresh), 3);
      expect(server.files, hasLength(9));
    });

    test('files are copied and checked while others upload', () async {
      var uploading = 0;
      var copiedWhileUploading = 0;
      var peakUploads = 0;
      server.beforeUpload = (path, attempt) async {
        peakUploads = ++uploading > peakUploads ? uploading : peakUploads;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        uploading--;
      };
      device.beforeExport = (name) {
        if (uploading > 0) copiedWhileUploading++;
      };
      for (var i = 0; i < 12; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      final stages = <String>[];
      var ticks = DateTime(2025);
      await SyncEngine(
        client: server,
        access: device,
        journal: journal,
        progress: progress,
        check: (_) {},
        onChanged: () {
          final line = [
            if (progress.copying > 0) 'c',
            if (progress.checking > 0) 'k',
            if (progress.uploading > 0) 'u',
          ].join();
          if (line.isNotEmpty) stages.add(line);
        },
        maxUploads: 3,
        prefetch: 3,
        clock: () => ticks = ticks.add(const Duration(seconds: 1)),
      ).run(account, pair(concurrency: 3));
      expect(server.files, hasLength(12));
      expect(peakUploads, lessThanOrEqualTo(3));
      expect(copiedWhileUploading, greaterThan(0));
      // Every step was shown, and nothing is left counted afterwards.
      expect(stages.join(), allOf(contains('c'), contains('k'), contains('u')));
      expect(
        [progress.copying, progress.checking, progress.uploading],
        [0, 0, 0],
      );
    });

    test(
      'each file in hand is listed with its own step while it uploads',
      () async {
        final seen = <String>[];
        server.beforeUpload = (path, attempt) async {
          for (final f in progress.active) {
            seen.add('${f.name}:${f.step}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        };
        for (var i = 0; i < 4; i++) {
          device.add('f$i.jpg', bytes(i));
        }
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          maxUploads: 3,
          prefetch: 2,
        ).run(account, pair(concurrency: 3));
        expect(seen.where((s) => s.endsWith(':Uploading')), isNotEmpty);
        expect(seen.every((s) => s.contains('.jpg:')), isTrue);
        expect(progress.active, isEmpty);
        expect(progress.fraction, 1);
      },
    );

    test(
      'a retry after a dropped connection reuses the copy already made',
      () async {
        device.add('big.mp4', bytes(1));
        var tries = 0;
        server.beforeUpload = (path, attempt) {
          if (++tries <= 2) {
            throw const CloudException('Upload timed out.', retryable: true);
          }
        };
        final duringRetry = <double?>[];
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          pause: (_) async => duringRetry.add(progress.fraction),
        ).run(account, pair());
        expect(duringRetry, isNotEmpty);
        expect(duringRetry, everyElement(closeTo(0.2, 0.001)));
        expect(server.files, hasLength(1));
        expect(tries, 3);
        // Taken off the phone once, not once per try.
        expect(device.exports, 1);
        expect(progress.active, isEmpty);
      },
    );

    test(
      'a very large file does not stop the small ones from copying',
      () async {
        // A 600 MB file and several small ones. Its copy is held open, and the
        // small files still go through meanwhile.
        final hold = Completer<void>();
        device.add('huge.mp4', [...bytes(100), ...bytes(101), ...bytes(102)]);
        for (var i = 0; i < 4; i++) {
          device.add('s$i.jpg', bytes(i));
        }
        var smallDone = 0;
        device.beforeExport = (name) async {
          if (name == 'huge.mp4') {
            await Future.doWhile(() async {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              return smallDone < 4;
            });
            hold.complete();
          }
        };
        server.beforeUpload = (path, attempt) {
          if (path.last.startsWith('s')) smallDone++;
        };
        await SyncEngine(
              client: server,
              access: device,
              journal: journal,
              progress: progress,
              check: (_) {},
              onChanged: () {},
              maxUploads: 3,
              prefetch: 3,
              bigFile: 64,
            )
            .run(account, pair(concurrency: 3))
            .timeout(const Duration(seconds: 20));
        expect(hold.isCompleted, isTrue);
        expect(smallDone, 4);
      },
    );

    test(
      'a large file goes in pieces and a cut connection resumes where it stopped',
      () async {
        // 40 bytes in pieces of 10: four pieces. The connection drops while the
        // third is being taken, once.
        device.add('movie.mp4', List.generate(40, (i) => i + 1));
        server.pieceSize = 10;
        server.beforePiece = (path, piece, attempt) {
          if (piece == 2 && attempt == 1) {
            throw const CloudException('Upload interrupted.', retryable: true);
          }
        };
        final progress = SyncProgress();
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          resumableFrom: 20,
          clock: () => now = now.add(const Duration(milliseconds: 1)),
          pause: (_) async {},
        ).run(account, pair(concurrency: 1));
        expect(server.files, hasLength(1));
        expect(server.files.values.single.size, 40);
        // Every piece went once: the first two were not sent again.
        expect(server.piecesSent, 4);
        // And the file was taken off the phone once.
        expect(device.exports, 1);
        expect(server.pieces, isEmpty);
      },
    );

    test(
      'a very large file being uploaded does not keep the others waiting',
      () async {
        // The large file is bigger than all the copy space. It must not hold the
        // small files back while it uploads; here it only finishes once they have.
        device.add('huge.mp4', [...bytes(100), ...bytes(101), ...bytes(102)]);
        for (var i = 0; i < 4; i++) {
          device.add('s$i.jpg', bytes(i));
        }
        var smallDone = 0;
        server.beforeUpload = (path, attempt) async {
          if (path.last == 'huge.mp4') {
            await Future.doWhile(() async {
              await Future<void>.delayed(const Duration(milliseconds: 5));
              return smallDone < 4;
            });
          } else {
            smallDone++;
          }
        };
        await SyncEngine(
              client: server,
              access: device,
              journal: journal,
              progress: progress,
              check: (_) {},
              onChanged: () {},
              maxUploads: 3,
              prefetch: 3,
              bigFile: 64,
              stagedBudget: 40,
            )
            .run(account, pair(concurrency: 3))
            .timeout(const Duration(seconds: 20));
        expect(server.files, hasLength(5));
      },
    );

    test(
      'a file waiting for an upload place shows as queued, not checking',
      () async {
        for (var i = 0; i < 4; i++) {
          device.add('f$i.jpg', bytes(i));
        }
        final steps = <String>[];
        server.beforeUpload = (path, attempt) async {
          // While this upload is held, the others have been copied and checked
          // and are waiting for a place.
          await Future<void>.delayed(const Duration(milliseconds: 40));
          steps.addAll(progress.active.map((f) => f.step));
        };
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
          maxUploads: 1,
          prefetch: 3,
        ).run(account, pair(concurrency: 1));
        expect(steps, contains(ActiveFile.queue));
        expect(steps, isNot(contains(ActiveFile.check)));
        expect(server.files, hasLength(4));
      },
    );

    test('a small file is not sent in pieces', () async {
      device.add('small.jpg', bytes(1));
      await SyncEngine(
        client: server,
        access: device,
        journal: journal,
        progress: progress,
        check: (_) {},
        onChanged: () {},
        resumableFrom: 100,
      ).run(account, pair(concurrency: 1));
      expect(server.files, hasLength(1));
      expect(server.piecesSent, 0);
    });

    test(
      'a fingerprint taken while copying is used without reading again',
      () async {
        final known = _KnownChecksums(device);
        for (var i = 0; i < 3; i++) {
          device.add('f$i.jpg', bytes(i));
        }
        await SyncEngine(
          client: server,
          access: known,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
        ).run(account, pair(concurrency: 3));
        expect(known.asked, 3);
        // The server checks each upload against the fingerprint it was given.
        expect(server.files, hasLength(3));
      },
    );

    test('identical files in flight together are stored once', () async {
      server.beforeUpload = (path, attempt) =>
          Future<void>.delayed(const Duration(milliseconds: 20));
      for (var i = 0; i < 6; i++) {
        device.add('same$i.jpg', bytes(7));
      }
      await run();
      expect(server.uploads, 1);
      expect(server.files, hasLength(1));
      expect(progress.recognised, 5);
      expect(
        await journal.receiptsFor('p', [
          for (var i = 0; i < 6; i++) ['same$i.jpg'],
        ]),
        hasLength(6),
        reason: 'every file still has its own record',
      );
      final uploads = server.uploads;
      await run();
      expect(server.uploads, uploads);
    });

    test('identical files do not slow down different ones', () async {
      var now = 0, most = 0;
      server.beforeUpload = (path, attempt) async {
        most = ++now > most ? now : most;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        now--;
      };
      for (var i = 0; i < 3; i++) {
        device.add('same$i.jpg', bytes(7));
      }
      for (var i = 0; i < 6; i++) {
        device.add('other$i.jpg', bytes(20 + i));
      }
      await SyncEngine(
        client: server,
        access: device,
        journal: journal,
        progress: progress,
        check: (_) {},
        onChanged: () {},
      ).run(
        account,
        FolderPair(
          id: 'p',
          account: 'a|b',
          name: 'Camera',
          folder: const DeviceFolder('t', 'Camera', 'camera'),
          remote: const ['Backup'],
          wifiOnly: false,
        ),
      );
      expect(server.uploads, 7);
      expect(most, 3);
    });

    test('a saved backup that has the old default of one gets the new one', () {
      final json = pair().toJson()..['uploadConcurrency'] = 1;
      expect(FolderPair.fromJson(json).uploadConcurrency, 3);
      json['uploadConcurrency'] = 2;
      expect(FolderPair.fromJson(json).uploadConcurrency, 2);
    });

    test(
      'folders and records stay correct when files go in parallel',
      () async {
        for (var i = 0; i < 40; i++) {
          device.add('Trips/Rome/f$i.jpg', bytes(i));
        }
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: progress,
          check: (_) {},
          onChanged: () {},
        ).run(
          account,
          FolderPair(
            id: 'p',
            account: 'a|b',
            name: 'Camera',
            folder: const DeviceFolder('t', 'Camera', 'camera'),
            remote: const ['Backup'],
            wifiOnly: false,
          ),
        );
        expect(server.files, hasLength(40));
        expect(server.folderRequests, 3, reason: 'each folder made once');
        expect(progress.failed, 0);
        expect(progress.conflicts, 0);
      },
    );
  });

  group('backing up again', () {
    test('finds files an older version uploaded without a checksum', () async {
      server.dropFingerprints = true;
      for (var i = 0; i < 5; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      await run();
      await journal.resetReceipts('p');
      await run();
      expect(server.files.length, 5);
      expect(server.uploads, 5);
      expect(progress.conflicts, 0);
      expect(progress.recognised, 5);
      // Each photo may read one same-size look-alike, then its own copy.
      expect(server.downloads, lessThanOrEqualTo(10));
    });

    test('does not read files back when the server has the checksum', () async {
      for (var i = 0; i < 5; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      await run();
      await journal.resetReceipts('p');
      await run();
      expect(server.files.length, 5);
      expect(server.downloads, 0);
    });

    test(
      'keeps both when the name and size match but the content differs',
      () async {
        server.dropFingerprints = true;
        device.add('a.jpg', bytes(1));
        await run();
        await journal.resetReceipts('p');
        device.add('a.jpg', [9, 9, 9, ...bytes(1).skip(3)]);
        await run();
        expect(server.files.length, 2);
      },
    );
  });

  group('a file that changes on the device', () {
    test(
      'touched but unchanged is not uploaded again, even without a stored checksum',
      () async {
        server.dropFingerprints = true;
        device.add('a.jpg', bytes(1), modified: 1000);
        await run();
        for (var i = 1; i <= 4; i++) {
          device.add('a.jpg', bytes(1), modified: 1000 + i);
          await run();
        }
        expect(server.files.keys, ['Backup/Camera/a.jpg']);
        expect(server.uploads, 1);
        expect(progress.conflicts, 0);
      },
    );

    test('an edit becomes a new version of the same server file', () async {
      server.dropFingerprints = true;
      device.add('a.jpg', bytes(1), modified: 1000);
      await run();
      device.add('a.jpg', bytes(2), modified: 2000);
      await run();
      device.add('a.jpg', bytes(3), modified: 3000);
      await run();
      expect(server.files.keys, ['Backup/Camera/a.jpg']);
      expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(3));
      expect(server.uploads, 3);
      expect(progress.conflicts, 0);
    });

    test('an edit keeps both when the server copy changed meanwhile', () async {
      device.add('a.jpg', bytes(1), modified: 1000);
      await run();
      server.put('Backup/Camera/a.jpg', bytes(9));
      device.add('a.jpg', bytes(2), modified: 2000);
      await run();
      expect(server.files.length, 2);
      expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(9));
    });

    test('an edit keeps working when the server copy was removed', () async {
      device.add('a.jpg', bytes(1), modified: 1000);
      await run();
      server.files.remove('Backup/Camera/a.jpg');
      device.add('a.jpg', bytes(2), modified: 2000);
      await run();
      expect(server.files['Backup/Camera/a.jpg']!.bytes, bytes(2));
    });
  });

  group('file marks', () {
    Future<Map<String, BackupState>> marks() async => {
      for (final mark in await engine().marks(pair())) mark.name: mark.state,
    };

    test('say which files are on the server and which are waiting', () async {
      device.add('a.jpg', bytes(1), id: 'image:1');
      device.add('b.jpg', bytes(2), id: 'image:2');
      await run();
      device.add('c.jpg', bytes(3), id: 'image:3');
      final before = server.uploads;
      final found = await engine().marks(pair());
      expect(
        found.map((m) => m.id),
        unorderedEquals(['image:1', 'image:2', 'image:3']),
      );
      expect(await marks(), {
        'a.jpg': BackupState.backedUp,
        'b.jpg': BackupState.backedUp,
        'c.jpg': BackupState.waiting,
      });
      // Reading the marks changed nothing.
      expect(server.uploads, before);
      expect(device.exports, 2);
    });

    test('say a file that could not be backed up has failed', () async {
      device.add('a.jpg', bytes(1));
      device.beforeExport = (_) =>
          throw const FormatException('Cannot read this file.');
      await run();
      expect(await marks(), {'a.jpg': BackupState.failed});
      // Still failed once it is given up on and no longer tried.
      for (var i = 0; i < 5; i++) {
        await run();
      }
      expect(await marks(), {'a.jpg': BackupState.failed});
    });

    test(
      'carry the size, so a source with no ids can still be matched',
      () async {
        device.add('a.jpg', bytes(1));
        final mark = (await engine().marks(pair())).single;
        expect(mark.size, 32);
        expect(mark.id, isNull);
      },
    );
  });

  group('a dry run', () {
    Future<BackupPreview> preview() => engine().preview(account, pair());

    test('says what a run would do and changes nothing', () async {
      device.add('Rome/a.jpg', bytes(1), modified: 1000000000000);
      device.add('Rome/b.jpg', bytes(2), modified: 1200000000000);
      device.add('Paris/c.jpg', bytes(3), modified: 1400000000000);
      device.add('top.jpg', bytes(4), modified: 1500000000000);
      final result = await preview();
      expect(result.found, 4);
      expect(result.toUpload, 4);
      expect(result.bytes, 128);
      expect(result.alreadyBackedUp, 0);
      expect(result.isEmpty, isFalse);
      // Nothing was done: no upload, no folder, no record, no copy of a file.
      expect(server.uploads, 0);
      expect(server.moves, 0);
      expect(server.folders, {'', 'Backup'});
      expect(server.folderRequests, 0);
      expect(device.exports, 0);
      expect(
        await journal.receiptsFor('p', [
          ['top.jpg'],
          ['Rome', 'a.jpg'],
        ]),
        isEmpty,
      );
      expect(device.staging.listSync(), isEmpty);
    });

    test(
      'breaks the work down by folder, biggest first, with the date range',
      () async {
        device.add('Rome/a.jpg', bytes(1), modified: 1000000000000);
        device.add('Rome/b.jpg', bytes(2), modified: 1200000000000);
        device.add('Paris/c.jpg', bytes(3), modified: 1400000000000);
        device.add('top.jpg', bytes(4), modified: 1500000000000);
        final result = await preview();
        expect(
          [for (final f in result.folders) (f.name, f.files)],
          [('Rome', 2), ('Camera', 1), ('Paris', 1)],
        );
        expect(
          result.oldest,
          DateTime.fromMillisecondsSinceEpoch(1000000000000),
        );
        expect(
          result.newest,
          DateTime.fromMillisecondsSinceEpoch(1500000000000),
        );
      },
    );

    test('counts what is already backed up and what keeps failing', () async {
      for (var i = 0; i < 5; i++) {
        device.add('old$i.jpg', bytes(i));
      }
      await run();
      device.add('bad.jpg', bytes(101));
      device.beforeExport = (name) {
        if (name == 'bad.jpg') {
          throw const FormatException('Cannot read this file.');
        }
      };
      for (var i = 0; i < 5; i++) {
        await run();
      }
      device.add('new.jpg', bytes(100));
      final result = await preview();
      expect(result.found, 7);
      expect(result.alreadyBackedUp, 5);
      expect(result.blocked, 1);
      expect(result.toUpload, 1);
    });

    test('knows whether the destination already exists', () async {
      device.add('a.jpg', bytes(1));
      expect((await preview()).destinationExists, isFalse);
      server.folders.add('Backup/Camera');
      expect((await preview()).destinationExists, isTrue);
    });

    test('still works when the server cannot be reached', () async {
      device.add('a.jpg', bytes(1));
      final offline = SyncEngine(
        client: _Offline(server),
        access: device,
        journal: journal,
        progress: SyncProgress(),
        check: (_) {},
        onChanged: () {},
      );
      final result = await offline.preview(account, pair());
      expect(result.toUpload, 1);
      expect(result.destinationExists, isNull);
    });

    test('is exactly what the real run then does', () async {
      for (var i = 0; i < 30; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      final before = await preview();
      await run();
      expect(progress.toUpload, before.toUpload);
      expect(progress.bytesTotal, before.bytes);
      expect(server.uploads, before.toUpload);
      final after = await preview();
      expect(after.isEmpty, isTrue);
      expect(after.alreadyBackedUp, 30);
    });

    test(
      'says there is nothing to do for an empty or finished folder',
      () async {
        expect((await preview()).isEmpty, isTrue);
        expect((await preview()).found, 0);
      },
    );
  });

  group('progress', () {
    test('counts what is there, what is done, and what is left', () async {
      for (var i = 0; i < 10; i++) {
        device.add('f$i.jpg', bytes(i));
      }
      await run();
      expect(progress.found, 10);
      expect(progress.toUpload, 10);
      expect(progress.bytesTotal, 320);
      expect(progress.bytesDone, 320);
      expect(progress.remaining, 0);
      expect(progress.fraction, 1);
      device.add('new.jpg', bytes(99));
      await run();
      expect(progress.alreadyBackedUp, 10);
      expect(progress.toUpload, 1);
    });
  });
}

/// A server that cannot be reached.
class _Offline extends FakeServer {
  _Offline(FakeServer other) {
    folders
      ..clear()
      ..addAll(other.folders);
  }

  @override
  Future<RemoteStat?> stat(Account account, List<String> path) async =>
      throw const SocketException('unreachable');
}

/// A device that says it fingerprinted every copy itself, with the right value.
class _KnownChecksums implements FolderAccess, StagedChecksums {
  _KnownChecksums(this.inner);

  final FakeDevice inner;
  int asked = 0;

  @override
  Future<String?> checksumOf(File staged) async {
    asked++;
    return sha1Of(await staged.readAsBytes());
  }

  @override
  Future<DeviceFolder?> pick() => inner.pick();
  @override
  Future<List<DeviceEntry>> list(String token, List<String> path) =>
      inner.list(token, path);
  @override
  Future<File> export(String token, List<String> path, DeviceEntry expected) =>
      inner.export(token, path, expected);
  @override
  Future<File> stage() => inner.stage();
  @override
  Future<DeviceEntry> import(String token, List<String> path, File staged) =>
      inner.import(token, path, staged);
  @override
  Future<void> discard(File staged) => inner.discard(staged);
  @override
  Future<void> clearStaging() => inner.clearStaging();
  @override
  Future<SyncConditions> conditions() => inner.conditions();
}
