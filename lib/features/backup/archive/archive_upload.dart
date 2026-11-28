import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import 'takeout_archive.dart';

/// What an archive upload did.
class ArchiveUploadResult {
  int copied = 0;
  int skipped = 0;
  int failed = 0;
}

/// Uploads the photos and videos of an export into an account folder. A file the
/// folder already has with the same name and size is skipped, so running the
/// same rule again does not upload it twice.
class ArchiveUpload {
  ArchiveUpload({required this.client, required this.archive});

  final CloudBackend client;
  final TakeoutArchive archive;

  Future<ArchiveUploadResult> run({
    required Account target,
    required List<String> targetPath,
  }) async {
    final result = ArchiveUploadResult();
    final existing = await _existing(target, targetPath, targetPath);
    for (final item in archive.media()) {
      if (existing[item.name] == item.size) {
        result.skipped++;
        continue;
      }
      try {
        await client.uploadNew(
          target,
          [...targetPath, item.name],
          archive.read(item),
          item.size,
          modified: item.modified,
        );
        result.copied++;
      } on Object {
        result.failed++;
      }
    }
    return result;
  }

  /// Names of the files already in the target folder, at any depth, relative to
  /// [base], with their sizes.
  Future<Map<String, int>> _existing(
    Account target,
    List<String> path,
    List<String> base,
  ) async {
    final found = <String, int>{};
    final listing = await client.listFolder(target, path);
    for (final child in listing.children) {
      if (child.isDirectory) {
        found.addAll(await _existing(target, child.path, base));
      } else {
        found[child.path.sublist(base.length).join('/')] = child.size;
      }
    }
    return found;
  }
}
