import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/engine/sync_runner.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/features/backup/platform/sync_run_lock.dart';
import 'package:ncloud/features/backup/state/sync_journal.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ncloud/providers/nextcloud/nextcloud_account.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a rule from one account to another copies the photos through the runner',
    () async {
      final root = await Directory.systemTemp.createTemp('route');
      addTearDown(() => root.delete(recursive: true));
      final home = fixtures.account;
      final work = NextcloudAccount(
        server: Uri.parse('https://work.example/nextcloud'),
        loginName: 'bob@example.com',
        appPassword: 'app-password',
        userId: 'bob',
        displayName: 'Bob',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeFolderAccess.channel, (call) async {
            return switch (call.method) {
              'permission' => 'granted',
              _ => null,
            };
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(NativeFolderAccess.channel, null),
      );
      final cloud = MemoryCloud();
      cloud.store(home)['Photos/a.jpg'] = Uint8List.fromList([1, 2, 3]);
      cloud.store(home)['Photos/notes.txt'] = Uint8List.fromList([9]);

      final pair = FolderPair(
        id: 'copy-home-to-work',
        account: syncAccount(work),
        sourceAccount: syncAccount(home),
        name: 'Copy',
        folder: const DeviceFolder('copy', 'Copy', 'copy'),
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
        accountKey: () => syncAccount(work),
        onChanged: () {},
        headless: true,
        signedInAccount: (key) => key == syncAccount(home) ? home : null,
      );

      final outcome = await runner.run(work, pair);
      expect(outcome.state?['error'], isNull, reason: '${outcome.state}');
      expect(cloud.uploaded, ['Photos/Copy/a.jpg']);
      expect(cloud.store(work)['Photos/Copy/a.jpg'], [1, 2, 3]);
      expect(cloud.store(work).containsKey('Photos/Copy/notes.txt'), isFalse);
    },
  );
}
