import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/engine/sync_runner.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/backup/platform/sync_run_lock.dart';
import 'package:ncloud/features/backup/state/sync_journal.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a rule from an account to the device downloads its photos through the runner',
    () async {
      final root = await Directory.systemTemp.createTemp('to-device');
      addTearDown(() => root.delete(recursive: true));
      final home = fixtures.account;
      final cloud = MemoryCloud();
      cloud.store(home)
        ..['Photos/a.jpg'] = Uint8List.fromList([1, 2, 3])
        ..['Photos/Trips/b.mp4'] = Uint8List.fromList([4, 5])
        ..['Photos/notes.txt'] = Uint8List.fromList([9]);

      // The device folder: staged files are written here by the app's own
      // stage, import and discard calls, which go through the native channel.
      final device = <String, Uint8List>{};
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(NativeFolderAccess.channel, (
        call,
      ) async {
        final args = call.arguments as Map<dynamic, dynamic>? ?? const {};
        switch (call.method) {
          case 'permission':
            return 'granted';
          case 'stage':
            return '${root.path}/stage-${device.length}-${DateTime.now().microsecondsSinceEpoch}';
          case 'import':
            final staged = File(args['staged'] as String);
            final path = (args['path'] as List<dynamic>).cast<String>();
            device[path.join('/')] = await staged.readAsBytes();
            return {
              'name': path.last,
              'directory': false,
              'size': device[path.join('/')]!.length,
              'modified': 0,
            };
          case 'discard':
            final staged = File(args['staged'] as String);
            if (await staged.exists()) await staged.delete();
            return null;
          case 'list':
            return <Map<String, Object?>>[];
          default:
            return null;
        }
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          NativeFolderAccess.channel,
          null,
        ),
      );

      final pair = FolderPair(
        id: 'download-home-to-device',
        account: syncAccount(home),
        sourceAccount: syncAccount(home),
        toDevice: true,
        name: 'Downloads',
        folder: const DeviceFolder('downloads', 'Downloads', 'downloads'),
        remote: const ['Photos'],
        wifiOnly: false,
      );
      final runner = SyncRunner(
        client: cloud,
        access: NativeFolderAccess(),
        journal: SyncJournal(
          path: '${root.path}/journal.db',
          factory: databaseFactoryFfi,
        ),
        runLock: InProcessSyncRunLock(),
        foreground: () => true,
        accountKey: () => syncAccount(home),
        onChanged: () {},
        headless: true,
        signedInAccount: (key) => key == syncAccount(home) ? home : null,
      );

      final outcome = await runner.run(home, pair);

      expect(outcome.state?['error'], isNull, reason: '${outcome.state}');
      expect(device['a.jpg'], [1, 2, 3]);
      expect(device['Trips/b.mp4'], [4, 5]);
      expect(device.containsKey('notes.txt'), isFalse);
      expect(outcome.state?['status'], 'success');
    },
  );
}
