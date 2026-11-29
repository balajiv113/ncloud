import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/model/backup_route.dart';
import 'package:ncloud/features/backup/platform/sync_run_lock.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late BackupController controller;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('archive-rule');
    controller = BackupController(
      client: MemoryCloud() as CloudBackend,
      account: () => fixtures.account,
      journal: SyncJournal(
        path: '${root.path}/journal.db',
        factory: databaseFactoryFfi,
      ),
      runLock: InProcessSyncRunLock(),
    );
    await controller.load();
  });

  tearDown(() async {
    controller.dispose();
    await root.delete(recursive: true);
  });

  Future<String> export() async {
    final archive = Archive()
      ..addFile(ArchiveFile('Takeout/Google Photos/a.jpg', 3, [1, 2, 3]));
    final file = File('${root.path}/takeout.zip');
    await file.writeAsBytes(ZipEncoder().encode(archive));
    return file.path;
  }

  test(
    'an export becomes an archive rule into the signed-in account',
    () async {
      final path = await export();
      await controller.addArchive('Takeout', path, remote: const ['Imports']);

      final rule = controller.pairs.single;
      expect(rule.sourceArchive, path);
      expect(rule.account, isNotEmpty);
      expect(routeOf(rule), BackupRoute.archiveToAccount);
      expect(rule.remote, ['Imports']);
    },
  );

  test('a file that is not a zip export is refused', () async {
    final text = File('${root.path}/notes.txt')..writeAsStringSync('x');
    expect(
      () => controller.addArchive('Notes', text.path),
      throwsA(isA<CloudException>()),
    );
    expect(controller.pairs, isEmpty);
  });

  test(
    'previewing an export counts its photos without the device folder',
    () async {
      final path = await export();
      await controller.addArchive('Takeout', path, remote: const ['Imports']);
      final preview = await controller.preview(controller.pairs.single);
      expect(preview.found, 1);
      expect(preview.toUpload, 1);
      expect(preview.bytes, 3);
      expect(preview.blocked, 0);
    },
  );

  test('a missing export is refused', () async {
    expect(
      () => controller.addArchive('Takeout', '${root.path}/missing.zip'),
      throwsA(isA<CloudException>()),
    );
    expect(controller.pairs, isEmpty);
  });
}
