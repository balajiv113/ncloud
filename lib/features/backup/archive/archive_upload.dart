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
    for (var depth = 1; depth <= targetPath.length; depth++) {
      await client.ensureFolder(target, targetPath.sublist(0, depth));
    }
    final existing = await _existing(target, targetPath, targetPath);
    for (final item in archive.media()) {
      final name = _nameFor(item, existing);
      if (name == null) {
        result.skipped++;
        continue;
      }
      try {
        await client.uploadNew(
          target,
          [...targetPath, name],
          archive.read(item),
          item.size,
          modified: item.modified,
        );
        existing[name] = item.size;
        result.copied++;
      } on Object {
        result.failed++;
      }
    }
    return result;
  }

  /// The name [item] is stored under: its own name, or the first numbered name
  /// (`IMG (2).jpg`, `IMG (3).jpg`, ...) that is free or already holds this file.
  /// Returns null when the file is already there, so it is skipped.
  static String? _nameFor(ArchiveMedia item, Map<String, int> existing) {
    final dot = item.name.lastIndexOf('.');
    final stem = dot < 0 ? item.name : item.name.substring(0, dot);
    final extension = dot < 0 ? '' : item.name.substring(dot);
    for (var n = 1; ; n++) {
      final name = n == 1 ? item.name : '$stem ($n)$extension';
      final size = existing[name];
      if (size == null) return name;
      if (size == item.size) return null;
    }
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
