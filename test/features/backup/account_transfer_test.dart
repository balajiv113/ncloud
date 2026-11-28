import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/engine/account_transfer.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_account.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

final _home = fixtures.account;
final _work = NextcloudAccount(
  server: Uri.parse('https://work.example/nextcloud'),
  loginName: 'bob@example.com',
  appPassword: 'app-password',
  userId: 'bob',
  displayName: 'Bob',
);

void main() {
  test(
    'photos and videos are copied, folders recreated, and others skipped',
    () async {
      final cloud = MemoryCloud();
      cloud.store(_home)
        ..['Camera/a.jpg'] = Uint8List.fromList([1, 2, 3])
        ..['Camera/Trips/b.mp4'] = Uint8List.fromList([4, 5])
        ..['Camera/notes.txt'] = Uint8List.fromList([9]);

      final result = await AccountTransfer(client: cloud).run(
        source: _home,
        sourcePath: const ['Camera'],
        target: _work,
        targetPath: const ['Backup'],
      );

      expect(result.copied, 1 + 1, reason: 'a.jpg and b.mp4');
      expect(result.skipped, 0);
      expect(cloud.store(_work)['Backup/a.jpg'], [1, 2, 3]);
      expect(cloud.store(_work)['Backup/Trips/b.mp4'], [4, 5]);
      expect(cloud.store(_work).containsKey('Backup/notes.txt'), isFalse);
    },
  );

  test('running the same transfer again copies nothing twice', () async {
    final cloud = MemoryCloud();
    cloud.store(_home)['Camera/a.jpg'] = Uint8List.fromList([1, 2, 3]);
    final transfer = AccountTransfer(client: cloud);

    await transfer.run(
      source: _home,
      sourcePath: const ['Camera'],
      target: _work,
      targetPath: const ['Backup'],
    );
    final again = await transfer.run(
      source: _home,
      sourcePath: const ['Camera'],
      target: _work,
      targetPath: const ['Backup'],
    );

    expect(again.copied, 0);
    expect(again.skipped, 1);
    expect(cloud.uploaded, ['Backup/a.jpg']);
  });

  test('a file that fails is counted and does not stop the others', () async {
    final cloud = MemoryCloud();
    cloud.store(_home)
      ..['Camera/bad.jpg'] = Uint8List.fromList([1])
      ..['Camera/good.jpg'] = Uint8List.fromList([2]);
    final result =
        await AccountTransfer(
          client: _FailingDownload(cloud, 'Camera/bad.jpg'),
        ).run(
          source: _home,
          sourcePath: const ['Camera'],
          target: _work,
          targetPath: const ['Backup'],
        );
    expect(result.failed, 1);
    expect(result.copied, 1);
    expect(cloud.uploaded, ['Backup/good.jpg']);
  });
}

class _FailingDownload extends MemoryCloud {
  _FailingDownload(this._inner, this._failing);

  final MemoryCloud _inner;
  final String _failing;

  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    if (file.path.join('/') == _failing) throw StateError('network');
    return _inner.download(account, file, expectedRevision: expectedRevision);
  }

  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) => _inner.uploadNew(account, path, bytes, size);

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) => _inner.listFolder(account, path);

  @override
  Future<void> ensureFolder(Account account, List<String> path) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
