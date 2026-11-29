import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/archive/archive_upload.dart';
import 'package:ncloud/features/backup/archive/takeout_archive.dart';
import 'package:ncloud/models.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

Future<TakeoutArchive> _export(Directory dir) async {
  final archive = Archive()
    ..addFile(ArchiveFile('Takeout/Google Photos/Trips/a.jpg', 3, [1, 2, 3]))
    ..addFile(ArchiveFile('Takeout/Google Photos/Trips/b.mp4', 2, [4, 5]))
    ..addFile(
      ArchiveFile('Takeout/Google Photos/Trips/a.jpg.json', 2, [123, 125]),
    );
  final file = File('${dir.path}/takeout.zip');
  await file.writeAsBytes(ZipEncoder().encode(archive));
  return TakeoutArchive.open(file);
}

void main() {
  test(
    'the export\'s photos and videos are uploaded into the account folder',
    () async {
      final dir = await Directory.systemTemp.createTemp('archive-upload');
      addTearDown(() => dir.delete(recursive: true));
      final cloud = MemoryCloud();

      final result = await ArchiveUpload(
        client: cloud,
        archive: await _export(dir),
      ).run(target: fixtures.account, targetPath: const ['Imports']);

      expect(result.copied, 2);
      expect(cloud.uploaded, ['Imports/a.jpg', 'Imports/b.mp4']);
      expect(cloud.store(fixtures.account)['Imports/a.jpg'], [1, 2, 3]);
      expect(
        cloud.store(fixtures.account).keys.any((key) => key.endsWith('.json')),
        isFalse,
        reason: 'metadata is not uploaded',
      );
    },
  );

  test('running the same import again uploads nothing twice', () async {
    final dir = await Directory.systemTemp.createTemp('archive-upload');
    addTearDown(() => dir.delete(recursive: true));
    final archive = await _export(dir);
    final cloud = MemoryCloud();
    final upload = ArchiveUpload(client: cloud, archive: archive);

    await upload.run(target: fixtures.account, targetPath: const ['Imports']);
    final again = await upload.run(
      target: fixtures.account,
      targetPath: const ['Imports'],
    );

    expect(again.copied, 0);
    expect(again.skipped, 2);
    expect(cloud.uploaded, hasLength(2));
  });

  test(
    'two different files with the same name both upload, the second numbered',
    () async {
      final dir = await Directory.systemTemp.createTemp('archive-upload');
      addTearDown(() => dir.delete(recursive: true));
      final archive = Archive()
        ..addFile(ArchiveFile('Takeout/Photos/Trip/IMG.jpg', 3, [1, 2, 3]))
        ..addFile(
          ArchiveFile('Takeout/Photos/Beach/IMG.jpg', 4, [7, 8, 9, 10]),
        );
      final file = File('${dir.path}/takeout.zip');
      await file.writeAsBytes(ZipEncoder().encode(archive));
      final export = TakeoutArchive.open(file);
      final cloud = MemoryCloud();
      final upload = ArchiveUpload(client: cloud, archive: export);

      final result = await upload.run(
        target: fixtures.account,
        targetPath: const ['Imports'],
      );

      expect(result.copied, 2);
      expect(result.failed, 0);
      expect(cloud.store(fixtures.account)['Imports/IMG.jpg'], [1, 2, 3]);
      expect(cloud.store(fixtures.account)['Imports/IMG (2).jpg'], [
        7,
        8,
        9,
        10,
      ]);

      final again = await upload.run(
        target: fixtures.account,
        targetPath: const ['Imports'],
      );
      expect(again.copied, 0);
      expect(again.skipped, 2);
      expect(cloud.uploaded, hasLength(2));
    },
  );

  test(
    'a file the account refuses is counted and the rest still upload',
    () async {
      final dir = await Directory.systemTemp.createTemp('archive-upload');
      addTearDown(() => dir.delete(recursive: true));
      final cloud = _RefusingUploads(MemoryCloud(), refuse: 'Imports/a.jpg');

      final result = await ArchiveUpload(
        client: cloud,
        archive: await _export(dir),
      ).run(target: fixtures.account, targetPath: const ['Imports']);

      expect(result.failed, 1);
      expect(result.copied, 1);
      expect(cloud.inner.uploaded, ['Imports/b.mp4']);
    },
  );
}

class _RefusingUploads extends MemoryCloud {
  _RefusingUploads(this.inner, {required this.refuse});

  final MemoryCloud inner;
  final String refuse;

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) => inner.listFolder(account, path);

  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) async {
    if (path.join('/') == refuse) throw StateError('refused');
    return inner.uploadNew(account, path, bytes, size, modified: modified);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
