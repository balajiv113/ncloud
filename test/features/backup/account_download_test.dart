import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/engine/account_download.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/models.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import '../../support/memory_cloud.dart';

/// A device folder in memory. Files are stored by their full path, as the
/// native import writes them, and listing returns what is stored.
class _Device implements FolderAccess {
  _Device(this.dir);

  final Directory dir;
  final Map<String, Uint8List> files = {};
  int _staged = 0;

  @override
  Future<File> stage() async => File('${dir.path}/stage-${_staged++}');

  @override
  Future<DeviceEntry> import(
    String token,
    List<String> path,
    File staged,
  ) async {
    if (files.containsKey(path.join('/'))) throw StateError('exists');
    files[path.join('/')] = await staged.readAsBytes();
    return DeviceEntry(path.last, false, files[path.join('/')]!.length, 0);
  }

  @override
  Future<void> discard(File staged) async {
    if (await staged.exists()) await staged.delete();
  }

  @override
  Future<List<DeviceEntry>> list(String token, List<String> path) async {
    final prefix = path.isEmpty ? '' : '${path.join('/')}/';
    final children = <String, DeviceEntry>{};
    for (final entry in files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final parts = entry.key.substring(prefix.length).split('/');
      children[parts.first] = parts.length == 1
          ? DeviceEntry(parts.first, false, entry.value.length, 0)
          : DeviceEntry(parts.first, true, 0, 0);
    }
    return children.values.toList();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  test(
    'photos and videos from an account are written into the device folder',
    () async {
      final dir = await Directory.systemTemp.createTemp('download');
      addTearDown(() => dir.delete(recursive: true));
      final cloud = MemoryCloud();
      final source = fixtures.account;
      cloud.store(source)
        ..['Photos/a.jpg'] = Uint8List.fromList([1, 2, 3])
        ..['Photos/Trips/b.mp4'] = Uint8List.fromList([4, 5])
        ..['Photos/notes.txt'] = Uint8List.fromList([9]);
      final device = _Device(dir);

      final result = await AccountDownload(client: cloud, access: device).run(
        source: source,
        sourcePath: const ['Photos'],
        token: 'camera',
        devicePath: const ['Pictures', 'Backup'],
      );

      expect(result.copied, 2);
      expect(device.files['Pictures/Backup/a.jpg'], [1, 2, 3]);
      expect(device.files['Pictures/Backup/Trips/b.mp4'], [4, 5]);
      expect(device.files.containsKey('Pictures/Backup/notes.txt'), isFalse);
    },
  );

  test('running the same download again copies nothing twice', () async {
    final dir = await Directory.systemTemp.createTemp('download');
    addTearDown(() => dir.delete(recursive: true));
    final cloud = MemoryCloud();
    final source = fixtures.account;
    cloud.store(source)['Photos/a.jpg'] = Uint8List.fromList([1, 2, 3]);
    final device = _Device(dir);
    final download = AccountDownload(client: cloud, access: device);

    await download.run(
      source: source,
      sourcePath: const ['Photos'],
      token: 'camera',
      devicePath: const ['Pictures'],
    );
    final again = await download.run(
      source: source,
      sourcePath: const ['Photos'],
      token: 'camera',
      devicePath: const ['Pictures'],
    );

    expect(again.copied, 0);
    expect(again.skipped, 1);
  });

  test('a file that fails is counted and its staged file is removed', () async {
    final dir = await Directory.systemTemp.createTemp('download');
    addTearDown(() => dir.delete(recursive: true));
    final cloud = MemoryCloud();
    final source = fixtures.account;
    cloud.store(source)['Photos/bad.jpg'] = Uint8List.fromList([1]);
    final device = _Device(dir);
    final result =
        await AccountDownload(
          client: _FailingDownload(cloud, 'Photos/bad.jpg'),
          access: device,
        ).run(
          source: source,
          sourcePath: const ['Photos'],
          token: 'camera',
          devicePath: const ['Pictures'],
        );
    expect(result.failed, 1);
    expect(dir.listSync(), isEmpty);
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
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) => _inner.listFolder(account, path);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
