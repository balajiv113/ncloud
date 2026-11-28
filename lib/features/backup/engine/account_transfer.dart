import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';

/// What an account-to-account transfer did.
class AccountTransferResult {
  int copied = 0;
  int skipped = 0;
  int failed = 0;
}

/// Copies photos and videos from one signed-in account to another, through the
/// device: each file is downloaded from the source and uploaded to the target.
/// Folders below the source are recreated below the target. A file that the
/// target already has with the same name and size is skipped, so running the
/// same rule again does not copy it twice.
class AccountTransfer {
  AccountTransfer({required this.client});

  final CloudBackend client;

  Future<AccountTransferResult> run({
    required Account source,
    required List<String> sourcePath,
    required Account target,
    required List<String> targetPath,
  }) async {
    final result = AccountTransferResult();
    final existing = await _existingFiles(target, targetPath);
    for (final file in await _media(source, sourcePath)) {
      final relative = file.path.sublist(sourcePath.length);
      final destination = [...targetPath, ...relative];
      if (existing[relative.join('/')] == file.size) {
        result.skipped++;
        continue;
      }
      try {
        await client.ensureFolder(
          target,
          destination.sublist(0, destination.length - 1),
        );
        final download = await client.download(source, file);
        await client.uploadNew(
          target,
          destination,
          download.stream,
          file.size,
          modified: file.modified,
        );
        result.copied++;
      } on Object {
        result.failed++;
      }
    }
    return result;
  }

  /// Every photo and video under [path], at any depth.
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

  /// The files already under [path] in the target, at any depth, by their path
  /// relative to it, with their sizes.
  Future<Map<String, int>> _existingFiles(
    Account target,
    List<String> path,
  ) async {
    final found = <String, int>{};
    final listing = await client.listFolder(target, path);
    for (final child in listing.children) {
      if (child.isDirectory) {
        found.addAll(await _existingFiles(target, child.path));
      } else {
        found[child.path.sublist(path.length).join('/')] = child.size;
      }
    }
    return found;
  }
}
