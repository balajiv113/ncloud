import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import '../platform/folder_access.dart';

/// What an account-to-device download did.
class AccountDownloadResult {
  int copied = 0;
  int skipped = 0;
  int failed = 0;
}

/// Downloads photos and videos from a signed-in account into a device folder.
/// Each file is streamed from the account into a staged file, which is then
/// written into the folder. A file already in the folder with the same name and
/// size is skipped, so running the same rule again does not copy it twice.
class AccountDownload {
  AccountDownload({required this.client, required this.access});

  final CloudBackend client;
  final FolderAccess access;

  Future<AccountDownloadResult> run({
    required Account source,
    required List<String> sourcePath,
    required String token,
    required List<String> devicePath,
  }) async {
    final result = AccountDownloadResult();
    final existing = await _existing(token, devicePath, devicePath);
    for (final file in await _media(source, sourcePath)) {
      final relative = file.path.sublist(sourcePath.length);
      if (existing[relative.join('/')] == file.size) {
        result.skipped++;
        continue;
      }
      final staged = await access.stage();
      try {
        final download = await client.download(source, file);
        final sink = staged.openWrite();
        await sink.addStream(download.stream);
        await sink.close();
        await access.import(token, [...devicePath, ...relative], staged);
        result.copied++;
      } on Object {
        result.failed++;
      } finally {
        if (await staged.exists()) await access.discard(staged);
      }
    }
    return result;
  }

  Future<List<CloudFile>> _media(Account account, List<String> path) async {
    final found = <CloudFile>[];
    final listing = await client.listFolder(account, path);
    for (final child in listing.children) {
      if (child.isDirectory) {
        found.addAll(await _media(account, child.path));
      } else if (child.isMedia) {
        found.add(child);
      }
    }
    return found;
  }

  /// Files already under [path] on the device, at any depth, by their path
  /// relative to [base], with their sizes.
  Future<Map<String, int>> _existing(
    String token,
    List<String> path,
    List<String> base,
  ) async {
    final found = <String, int>{};
    for (final entry in await access.list(token, path)) {
      final entryPath = [...path, entry.name];
      if (entry.directory) {
        found.addAll(await _existing(token, entryPath, base));
      } else {
        found[entryPath.sublist(base.length).join('/')] = entry.size;
      }
    }
    return found;
  }
}
