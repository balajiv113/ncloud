import 'dart:typed_data';

import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/models.dart';

/// An account's files in memory, by account key. Only the calls a transfer
/// makes are implemented; anything else fails the test.
class MemoryCloud implements CloudBackend {
  final Map<String, Map<String, Uint8List>> files = {};
  final List<String> uploaded = [];

  String _key(Account account) => account.storageKey;

  static String _typeOf(String name) {
    if (name.endsWith('.mp4')) return 'video/mp4';
    if (name.endsWith('.txt')) return 'text/plain';
    return 'image/jpeg';
  }

  Map<String, Uint8List> store(Account account) =>
      files.putIfAbsent(_key(account), () => {});

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    final prefix = path.isEmpty ? '' : '${path.join('/')}/';
    final children = <String, CloudFile>{};
    for (final entry in store(account).entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final parts = entry.key.substring(prefix.length).split('/');
      final childPath = [...path, parts.first];
      if (parts.length == 1) {
        children[parts.first] = CloudFile(
          path: childPath,
          name: parts.first,
          isDirectory: false,
          contentType: _typeOf(parts.first),
          size: entry.value.length,
        );
      } else {
        children[parts.first] = CloudFile(
          path: childPath,
          name: parts.first,
          isDirectory: true,
          contentType: 'httpd/unix-directory',
        );
      }
    }
    return FolderListing(children: children.values.toList());
  }

  @override
  Future<void> ensureFolder(Account account, List<String> path) async {}

  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    final bytes = store(account)[file.path.join('/')]!;
    return CloudDownload(file, Stream.value(bytes));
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
  }) async {
    final data = Uint8List.fromList([
      for (final chunk in await bytes.toList()) ...chunk,
    ]);
    store(account)[path.join('/')] = data;
    uploaded.add(path.join('/'));
    return const UploadResult();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
