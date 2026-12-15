import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/engine/phone_removal.dart';
import 'package:ncloud/features/backup/engine/sync_engine.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:ncloud/models.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../nextcloud_client_test.dart' show account;
import '../../support/backup_fakes.dart';

void main() {
  sqfliteFfiInit();
  late Directory root;
  late FakeServer server;
  late RemovableDevice device;
  late SyncJournal journal;

  var trustNameSize = false;
  FolderPair pair() => FolderPair(
    trustNameSize: trustNameSize,
    id: 'p',
    account: 'a|b',
    name: 'Camera',
    folder: const DeviceFolder('t', 'Camera', 'camera'),
    remote: const ['Backup'],
    wifiOnly: false,
  );

  Future<void> run() => SyncEngine(
    client: server,
    access: device,
    journal: journal,
    progress: SyncProgress(),
    check: (_) {},
    onChanged: () {},
  ).run(account, pair());

  Future<RemovalPlan> plan([
    List<String> path = const ['Trips'],
    bool download = false,
  ]) async {
    final targets = await removalTargets(device, pair());
    final target = targets.firstWhere(
      (t) => t.path.join('/') == path.join('/'),
    );
    return planRemoval(
      verifyByDownload: download,
      client: server,
      access: device,
      journal: journal,
      session: account,
      pair: pair(),
      target: target,
    );
  }

  Future<RemovalResult> remove(
    RemovalPlan value, {
    bool Function()? stop,
    void Function(int, int)? progress,
  }) => removeFromPhone(
    client: server,
    access: device,
    remover: device,
    journal: journal,
    session: account,
    pair: pair(),
    plan: value,
    shouldStop: stop,
    onProgress: progress,
  );

  List<int> bytes(int i) => [i, i + 1, i + 2, 9, 9, 9];

  setUp(() async {
    trustNameSize = false;
    root = await Directory.systemTemp.createTemp('removal');
    server = FakeServer();
    device = RemovableDevice(await Directory('${root.path}/s').create());
    journal = SyncJournal(
      path: '${root.path}/j.db',
      factory: databaseFactoryFfi,
    );
  });
  tearDown(() async {
    await journal.close();
    await root.delete(recursive: true);
  });

  group('remove from device after upload', () {
    late BackupController sync;
    setUp(() async {
      sync = BackupController(
        client: server,
        account: () => account,
        access: device,
        journal: journal,
      );
      await sync.load();
    });
    tearDown(() => sync.dispose());
    Future<FolderPair> save({bool enabled = true}) async {
      await sync.add(
        'Phone',
        DeviceFolder.library(),
        ['Backup'],
        wifiOnly: false,
        removeAfterUpload: enabled,
        replacing: sync.pairs.firstOrNull,
      );
      return sync.pairs.single;
    }

    test(
      'opt-in only trashes new uploads, leaving previous backups and matches on the phone',
      () async {
        device.add('Camera/earlier.jpg', bytes(1), id: 'earlier');
        await sync.run(await save(enabled: false));
        expect(device.prompts, isEmpty);
        final rule = await save();
        expect((await journal.pair(rule.id))!.removeAfterUpload, isTrue);
        device.add('Camera/duplicate.jpg', bytes(1), id: 'duplicate');
        device.add('Camera/new.jpg', bytes(2), id: 'new');
        device.add('Trips/new.jpg', bytes(3), id: 'trip');
        await sync.run(rule);
        expect(sync.error, isNull);
        expect(device.prompts, [1, 1]);
        expect(
          device.entries.keys,
          unorderedEquals(['Camera/earlier.jpg', 'Camera/duplicate.jpg']),
        );
        expect(server.files, hasLength(3));
        expect(await journal.cleanupCount(rule.id), 0);
        await sync.run(rule);
        expect(device.prompts, [1, 1]);
      },
    );

    test(
      'declining the system prompt keeps the originals and never prompts again on refresh',
      () async {
        device.add('Camera/a.jpg', bytes(1), id: 'a');
        device.declineAt = 1;
        final rule = await save();
        await sync.run(rule);
        await sync.refreshResults();
        await sync.run(rule);
        expect(device.prompts, [1]);
        expect(device.entries, hasLength(1));
        expect(server.files, hasLength(1));
      },
    );

    test(
      'a partial run leaves every original in place until retry succeeds',
      () async {
        final rule = await save();
        device.add('Trips/a.jpg', bytes(1), id: 'a');
        device.add('Trips/b.jpg', bytes(2), id: 'b');
        device.beforeExport = (name) {
          if (name == 'b.jpg') throw const FormatException('Unreadable');
        };
        await sync.run(rule);
        expect(device.prompts, isEmpty);
        expect(device.entries, hasLength(2));
        expect(server.files, hasLength(1));
        device.beforeExport = null;
        await sync.retryFailed(rule);
        expect(device.prompts, [2]);
        expect(device.entries, isEmpty);
        expect(server.files, hasLength(2));
      },
    );

    test(
      'a new Live Photo resource never removes a previously saved sibling',
      () async {
        device.add('Trips/a.jpg', bytes(1), id: 'live');
        await sync.run(await save(enabled: false));
        device.add('Trips/a.mov', bytes(2), id: 'live');
        await sync.run(await save());
        expect(device.prompts, isEmpty);
        expect(device.entries, hasLength(2));
        expect(server.files, hasLength(2));
      },
    );

    test(
      'a scheduled upload is rechecked before trashing and keeps changed assets',
      () async {
        final rule = await save();
        device.add('a.jpg', bytes(1), id: 'old');
        device.add('b.jpg', bytes(2), id: 'b');
        device.add('c.jpg', bytes(3), id: 'c');
        await SyncEngine(
          client: server,
          access: device,
          journal: journal,
          progress: SyncProgress(),
          check: (_) {},
          onChanged: () {},
        ).run(account, rule);
        expect(await journal.cleanupCount(rule.id), 3);
        await journal.writeState(rule.id, {
          'status': 'success',
          'pendingCleanup': 3,
        });
        device.add('a.jpg', bytes(1), id: 'new');
        server.files.remove('Backup/Phone/b.jpg');
        await sync.refreshResults();
        expect(device.prompts, [1]);
        expect(device.entries.keys, unorderedEquals(['a.jpg', 'b.jpg']));
      },
    );
  });

  group('what can be cleared', () {
    test('lists albums and folders with their size, biggest first', () async {
      device.add('Trips/a.jpg', bytes(1));
      device.add('Trips/b.jpg', bytes(2));
      device.add('Screenshots/c.jpg', bytes(3));
      device.add('top.jpg', bytes(4));
      final targets = await removalTargets(device, pair());
      expect(
        [for (final t in targets) (t.name, t.files)],
        [('Trips', 2), ('Camera', 1), ('Screenshots', 1)],
      );
      expect(targets.first.bytes, 12);
    });
  });

  group('what is safe to remove', () {
    test(
      'parallel verification shares one cloud listing for the album',
      () async {
        for (var i = 0; i < 12; i++) {
          device.add('Trips/$i.jpg', bytes(i));
        }
        await run();
        final before = server.checksumListings;
        expect((await plan()).removable, hasLength(12));
        expect(server.checksumListings - before, 1);
      },
    );
    test(
      'cleanup excludes favorite assets as a unit and uses verified video sizes',
      () {
        RemovableFile part(
          String id,
          String filename,
          bool favorite, {
          int bytes = 100,
        }) {
          final path = ['Trips', filename];
          return RemovableFile(
            path,
            DeviceEntry(
              filename,
              false,
              -1,
              1,
              id: id,
              favorite: favorite,
              contentType: filename.endsWith('mov')
                  ? 'video/quicktime'
                  : 'image/jpeg',
            ),
            Receipt(
              path: path,
              target: path,
              version: 'v1',
              targetVersion: 'v1',
              size: bytes,
            ),
          );
        }

        final plan = RemovalPlan(
          target: const RemovalTarget('Trips', ['Trips'], 4, 0),
          kept: const [],
          removable: [
            part('pair', 'still.jpg', true),
            part('pair', 'clip.mov', false),
            part('movie', 'video.mov', false, bytes: 250 << 20),
            part('small', 'other.jpg', false),
          ],
        );
        final keep = plan.filtered(keepFavorites: true);
        expect(keep.removable.map((f) => f.entry.id), ['movie', 'small']);
        final videos = keep.filtered(largeVideos: true);
        expect(videos.removable.single.entry.id, 'movie');
        expect(videos.bytes, 250 << 20);
      },
    );

    test(
      'single-photo deletion only offers a verified and unique phone original',
      () async {
        final sync = BackupController(
          client: server,
          account: () => account,
          access: device,
          journal: journal,
          ios: false,
          android: false,
        );
        device.add('photo.jpg', bytes(4), id: 'primary');
        await sync.load();
        await sync.add('Camera', DeviceFolder.library(), [
          'Backup',
        ], wifiOnly: false);
        final rule = sync.pairs.single;
        await sync.run(rule);
        final original = CloudFile(
          path: [...rule.cloudRoot, 'photo.jpg'],
          name: 'photo.jpg',
          isDirectory: false,
          contentType: 'image/jpeg',
        );
        final link = await sync.deviceCopy(original);
        expect(link?.plan.removable.single.entry.id, 'primary');
        server.put(original.path.join('/'), bytes(5));
        expect(await sync.deviceCopy(original), isNull);
        final changed = await sync.removeFromPhoneWith(rule, link!.plan);
        expect(changed.removed, 0);
        expect(device.prompts, isEmpty);
        sync.dispose();
      },
    );
    test(
      'age filtering protects paired originals and rechecks identity before removal',
      () async {
        final old = DateTime.utc(2025).millisecondsSinceEpoch;
        device.add('Trips/still.jpg', bytes(1), id: 'live', modified: old);
        device.add(
          'Trips/motion.mov',
          bytes(2),
          id: 'live',
          modified: DateTime.utc(2026).millisecondsSinceEpoch,
        );
        device.add('Trips/single.jpg', bytes(3), id: 'other', modified: old);
        await run();
        final selected = (await plan()).filtered(cutoff: DateTime.utc(2025, 6));
        expect(selected.removable.single.entry.id, 'other');
        device.add(
          'Trips/single.jpg',
          bytes(3),
          id: 'replacement',
          modified: old,
        );
        expect((await remove(selected)).removed, 0);
        expect(device.prompts, isEmpty);
      },
    );
    test('only files backed up and still on the server unchanged', () async {
      device.add('Trips/a.jpg', bytes(1));
      device.add('Trips/b.jpg', bytes(2));
      await run();
      final result = await plan();
      expect(result.removable.map((f) => f.path.last).toSet(), {
        'a.jpg',
        'b.jpg',
      });
      expect(result.kept, isEmpty);
      expect(result.bytes, 12);
    });

    test('a file not backed up yet stays', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      device.add('Trips/new.jpg', bytes(2));
      final result = await plan();
      expect(result.removable.map((f) => f.path.last), ['a.jpg']);
      expect(result.kept.single.path.last, 'new.jpg');
      expect(result.kept.single.reason, KeepReason.notBackedUp);
    });

    test('a file edited since it was backed up stays', () async {
      device.add('Trips/a.jpg', bytes(1), modified: 1000);
      await run();
      device.add('Trips/a.jpg', bytes(7), modified: 2000);
      final result = await plan();
      expect(result.removable, isEmpty);
      expect(result.kept.single.reason, KeepReason.notBackedUp);
    });

    test('a file removed from the server stays', () async {
      device.add('Trips/a.jpg', bytes(1));
      device.add('Trips/b.jpg', bytes(2));
      await run();
      server.files.remove('Backup/Camera/Trips/a.jpg');
      final result = await plan();
      expect(result.removable.map((f) => f.path.last), ['b.jpg']);
      expect(result.kept.single.path.last, 'a.jpg');
      expect(result.kept.single.reason, KeepReason.notOnServer);
    });

    test('a file changed on the server stays', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      server.put('Backup/Camera/Trips/a.jpg', [9, 9]);
      final result = await plan();
      expect(result.removable, isEmpty);
      expect(result.kept.single.reason, KeepReason.notOnServer);
    });

    test(
      'a file the server gave a new revision is proven by its checksum',
      () async {
        device.add('Trips/a.jpg', bytes(1));
        await run();
        // A move, or anything the server does, gives the file a new revision.
        final old = server.files['Backup/Camera/Trips/a.jpg']!;
        server.files['Backup/Camera/Trips/a.jpg'] = (
          bytes: old.bytes,
          size: old.size,
          etag: '"another"',
          sha1: old.sha1,
        );
        final result = await plan();
        expect(result.removable.map((f) => f.path.last), ['a.jpg']);
        expect(result.kept, isEmpty);
      },
    );

    test('a new revision with a different checksum stays', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      final old = server.files['Backup/Camera/Trips/a.jpg']!;
      server.files['Backup/Camera/Trips/a.jpg'] = (
        bytes: old.bytes,
        size: old.size,
        etag: '"another"',
        sha1: 'not-the-same',
      );
      final result = await plan();
      expect(result.removable, isEmpty);
      expect(result.kept.single.reason, KeepReason.notOnServer);
    });

    test(
      'manual download proves only matching originals after backup',
      () async {
        trustNameSize = true;
        server.dropFingerprints = true;
        device.add('Trips/a.jpg', bytes(1));
        device.add('Trips/b.jpg', bytes(2));
        await run();
        expect((await plan()).removable, hasLength(2));
        server.put('Backup/Camera/Trips/a.jpg', bytes(1));
        server.put('Backup/Camera/Trips/b.jpg', bytes(3));
        final initial = await plan();
        expect(initial.keptFor(KeepReason.needsDownload), 2);
        expect(initial.removable, isEmpty);
        expect(server.downloads, 0);
        final checked = await plan(['Trips'], true);
        expect(checked.removable.single.path.last, 'a.jpg');
        expect(checked.kept.single.reason, KeepReason.notOnServer);
        expect((await plan()).removable.single.path.last, 'a.jpg');
        expect((await remove(checked)).removed, 1);
        expect(server.downloads, 2);
      },
    );

    test(
      'a name match is removable with the option on and not once it is off',
      () async {
        trustNameSize = true;
        device.add('Trips/a.jpg', bytes(9));
        server.put(
          'Backup/Camera/Trips/a.jpg',
          bytes(9),
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await run();
        expect(server.downloads, 0);
        expect((await plan()).removable.map((f) => f.path.last), ['a.jpg']);
        expect(server.downloads, 0);
        trustNameSize = false;
        expect((await plan()).removable, isEmpty);
      },
    );

    test(
      'a legacy metadata match is removable after one backup run with the option on',
      () async {
        trustNameSize = true;
        const path = ['Trips', 'a.jpg'];
        const remote = 'Backup/Camera/Trips/a.jpg';
        final data = bytes(7);
        device.add('Trips/a.jpg', data);
        server.put(
          remote,
          data,
          modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
        await journal.confirm(
          'p',
          path,
          device.entries['Trips/a.jpg']!.version,
          path,
          'metadata:"1"|6',
          size: data.length,
        );
        await run();
        final checked = await plan();
        expect(checked.removable.single.receipt.fingerprint, sha1Of(data));
        expect((await remove(checked)).removed, 1);
        expect(server.downloads, 0);
        expect(server.uploads, 0);
      },
    );

    test('changing a streamed copy before trash prevents removal', () async {
      trustNameSize = true;
      server.dropFingerprints = true;
      device.add('Trips/a.jpg', bytes(1));
      await run();
      server.put('Backup/Camera/Trips/a.jpg', bytes(1));
      final checked = await plan(['Trips'], true);
      expect(checked.removable, hasLength(1));
      server.put('Backup/Camera/Trips/a.jpg', bytes(2));
      expect((await remove(checked)).removed, 0);
      expect(device.prompts, isEmpty);
    });

    test('a new revision with no checksum to compare stays', () async {
      server.dropFingerprints = true;
      device.add('Trips/a.jpg', bytes(1));
      await run();
      final old = server.files['Backup/Camera/Trips/a.jpg']!;
      server.files['Backup/Camera/Trips/a.jpg'] = (
        bytes: old.bytes,
        size: old.size,
        etag: '"another"',
        sha1: null,
      );
      expect((await plan()).removable, isEmpty);
    });

    test(
      'a file moved on the server by the backup can be removed from the phone',
      () async {
        device.add('a.jpg', bytes(1));
        await run();
        device.entries.remove('a.jpg');
        device.contents.remove('a.jpg');
        device.add('Trips/a.jpg', bytes(1));
        await run();
        expect(server.moves, 1);
        final result = await plan();
        expect(result.removable.map((f) => f.path.last), ['a.jpg']);
      },
    );

    test('each file kept says exactly what did not match', () async {
      device.add('Trips/gone.jpg', bytes(1));
      device.add('Trips/size.jpg', bytes(2));
      device.add('Trips/sum.jpg', bytes(3));
      device.add('Trips/nosum.jpg', bytes(4));
      device.add('Trips/new.jpg', bytes(5));
      await run();
      device.add('Trips/late.jpg', bytes(6));
      server.files.remove('Backup/Camera/Trips/gone.jpg');
      server.put('Backup/Camera/Trips/size.jpg', [1]);
      Future<void> retag(String name, String? sha1) async {
        final old = server.files['Backup/Camera/Trips/$name']!;
        server.files['Backup/Camera/Trips/$name'] = (
          bytes: old.bytes,
          size: old.size,
          etag: '"other"',
          sha1: sha1,
        );
      }

      await retag('sum.jpg', 'different');
      await retag('nosum.jpg', null);
      final result = await plan();
      expect(result.keptFor(KeepReason.notOnServer), 3);
      expect(result.keptFor(KeepReason.needsDownload), 1);
      expect(result.removable.map((f) => f.path.last), ['new.jpg']);
      final byName = {for (final k in result.kept) k.path.last: k.detail};
      expect(
        byName['gone.jpg'],
        contains('not found at /Backup/Camera/Trips/gone.jpg'),
      );
      expect(byName['size.jpg'], contains('the size differs'));
      expect(byName['sum.jpg'], contains('its checksum is different'));
      expect(byName['nosum.jpg'], contains('no SHA-1 checksum'));
      expect(byName['late.jpg'], contains('no record'));
    });

    test('a removed server folder keeps everything in it', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      server.files.clear();
      server.folders.remove('Backup/Camera/Trips');
      expect((await plan()).kept.single.reason, KeepReason.notOnServer);
    });

    test('the parts of one photo go together or not at all', () async {
      device.add('Trips/live.heic', bytes(1), id: 'asset-1');
      device.add('Trips/live.mov', bytes(2), id: 'asset-1');
      device.add('Trips/other.heic', bytes(3), id: 'asset-2');
      await run();
      server.files.remove('Backup/Camera/Trips/live.mov');
      final result = await plan();
      expect(result.removable.map((f) => f.path.last), ['other.heic']);
      final reasons = {for (final k in result.kept) k.path.last: k.reason};
      expect(reasons['live.mov'], KeepReason.notOnServer);
      expect(reasons['live.heic'], KeepReason.partOfUnverified);
    });

    test('planning changes nothing', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      final uploads = server.uploads;
      await plan();
      expect(device.entries, hasLength(1));
      expect(server.files, hasLength(1));
      expect(server.uploads, uploads);
      expect(device.prompts, isEmpty);
    });
  });

  group('removing', () {
    test('a big album goes in batches, each one asked about', () async {
      for (var i = 0; i < 450; i++) {
        device.add('Trips/f$i.jpg', bytes(i));
      }
      await run();
      final seen = <int>[];
      final result = await remove(
        await plan(),
        progress: (done, total) => seen.add(done),
      );
      expect(result.stopped, isFalse);
      expect(result.removed, 450);
      expect(device.prompts, [200, 200, 50]);
      expect(device.entries, isEmpty);
      expect(seen, [0, 200, 400, 450]);
      expect(result.bytes, 450 * 6);
    });

    test('the server and the backup records are never touched', () async {
      device.add('Trips/a.jpg', bytes(1));
      await run();
      await remove(await plan());
      expect(server.files.keys, ['Backup/Camera/Trips/a.jpg']);
      expect(
        await journal.receiptsFor('p', [
          ['Trips', 'a.jpg'],
        ]),
        hasLength(1),
      );
      // The backup does not bring it back, and does not re-upload anything.
      final uploads = server.uploads;
      await run();
      expect(server.uploads, uploads);
      expect(device.entries, isEmpty);
    });

    test('declining a prompt stops there, keeping what was removed', () async {
      for (var i = 0; i < 450; i++) {
        device.add('Trips/f$i.jpg', bytes(i));
      }
      await run();
      device.declineAt = 2;
      final result = await remove(await plan());
      expect(result.stopped, isTrue);
      expect(result.removed, 200);
      expect(device.entries, hasLength(250));
      expect(device.prompts, hasLength(2));
    });

    test(
      'a batch is checked again, so a change since planning stops it',
      () async {
        for (var i = 0; i < 450; i++) {
          device.add('Trips/f$i.jpg', bytes(i));
        }
        await run();
        final value = await plan();
        device.beforePrompt = (n) {
          // After the first prompt the server loses a file from the next batch.
          if (n == 1) {
            server.files.remove(
              'Backup/Camera/Trips/${value.removable[250].path.last}',
            );
          }
        };
        final result = await remove(value);
        expect(result.stopped, isTrue);
        expect(result.removed, 200);
        expect(device.prompts, [
          200,
        ], reason: 'the second batch was never offered');
        expect(result.reason, contains('changed'));
      },
    );

    test('a file that changed on the phone since planning stops it', () async {
      device.add('Trips/a.jpg', bytes(1), modified: 1000);
      await run();
      final value = await plan();
      device.add('Trips/a.jpg', bytes(5), modified: 5000);
      final result = await remove(value);
      expect(result.stopped, isTrue);
      expect(result.removed, 0);
      expect(device.prompts, isEmpty);
      expect(device.entries, hasLength(1));
    });

    test('stopping between batches leaves the rest alone', () async {
      for (var i = 0; i < 450; i++) {
        device.add('Trips/f$i.jpg', bytes(i));
      }
      await run();
      var stop = false;
      device.beforePrompt = (_) => stop = true;
      final result = await remove(await plan(), stop: () => stop);
      expect(result.stopped, isTrue);
      expect(result.removed, 200);
      expect(device.entries, hasLength(250));
    });

    test('nothing removable asks nothing', () async {
      device.add('Trips/a.jpg', bytes(1));
      final value = await plan();
      expect(value.isEmpty, isTrue);
      final result = await remove(value);
      expect(result.removed, 0);
      expect(device.prompts, isEmpty);
    });
  });
}
