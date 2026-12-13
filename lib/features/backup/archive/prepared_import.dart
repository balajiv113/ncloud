import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:path_provider/path_provider.dart';

import '../platform/folder_access.dart';
import '../model/folder_pair.dart';
import 'export_metadata.dart';
import 'media_tags.dart';
import 'takeout_archive.dart';

typedef ImportReport = ({
  int files,
  int duplicates,
  int dates,
  int locations,
  int companions,
  int unmatched,
  int malformed,
  int reviewDates,
  int datedToday,
  int memories,
  int datedMemories,
});

/// The only files exposed to SyncEngine are the prepared originals and, for
/// formats without a lossless tag writer, their generated XMP companions.
class PreparedImport implements FolderAccess {
  PreparedImport(this.id, {this.base, this.device});
  final FolderAccess? device;
  final String id;
  final Directory? base;
  static const prefix = FolderPair.importPrefix;
  static bool matches(FolderPair pair) =>
      pair.folder.token == '$prefix${pair.id}' &&
      RegExp(r'^[a-f0-9]{32}$').hasMatch(pair.id);
  Future<Directory> directory() async {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid import identifier.');
    }
    final parent = base ?? await getApplicationSupportDirectory();
    return Directory('${parent.path}/media-imports/$id');
  }

  Future<ImportReport> prepare(
    ExportKind kind,
    List<String> paths,
    void Function(int, int) onProgress,
  ) async {
    final dir = await directory();
    if (await dir.exists()) {
      throw const FormatException('An import already uses this folder.');
    }
    await dir.create(recursive: true);
    final messages = ReceivePort();
    messages.listen((value) {
      if (value case (final int done, final int total)) onProgress(done, total);
    });
    try {
      await File('${dir.path}/.preparing').create();
      return await _background(kind, paths, dir.path, messages.sendPort);
    } on Object {
      await clearStaging();
      rethrow;
    } finally {
      messages.close();
    }
  }

  Future<void> cancel() async {
    final dir = await directory();
    if (await dir.exists()) await File('${dir.path}/.cancel').create();
  }

  Future<void> releaseMedia() async {
    final dir = await directory();
    final files = Directory('${dir.path}/files');
    if (await files.exists()) await files.delete(recursive: true);
  }

  /// Clean up only unfinished workspaces without a saved rule. Never remove
  /// an active, paused or retryable import, including another account's.
  static Future<void> recover(
    Directory? base,
    Future<bool> Function(String) saved,
  ) async {
    final parent = base ?? await getApplicationSupportDirectory();
    final root = Directory('${parent.path}/media-imports');
    if (!await root.exists()) return;
    await for (final dir in root.list(followLinks: false)) {
      if (dir is! Directory) continue;
      final id = dir.path.split('/').last;
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) continue;
      final marker = File('${dir.path}/.preparing');
      if (await marker.exists() && !await saved(id)) {
        await dir.delete(recursive: true);
      }
    }
  }

  static Future<ImportReport> _background(
    ExportKind kind,
    List<String> paths,
    String destination,
    SendPort progress,
  ) => Isolate.run(() => _extract(kind, paths, destination, progress));

  // Never use a ZIP entry as an absolute filesystem path. Reject traversal
  // rather than silently mapping it onto a different photo.
  static List<String> _parts(String path) {
    final parts = path.replaceAll('\\', '/').split('/');
    checkSyncPath(parts);
    if (parts.length > 60 || parts.first.contains(':')) {
      throw const FormatException('Invalid export path.');
    }
    return parts;
  }

  static ImportReport _extract(
    ExportKind kind,
    List<String> paths,
    String destination,
    SendPort progress,
  ) {
    final inputs = <InputFileStream>[];
    final media = <({ArchiveFile entry, String path})>[];
    final index = ExportIndex(kind);
    final cancel = File('$destination/.cancel');
    void check() {
      if (cancel.existsSync()) throw const FormatException('Import cancelled.');
    }

    void scan(File zip) {
      check();
      final input = InputFileStream(zip.path);
      inputs.add(input);
      final entries = <ArchiveFile>[];
      ZipDecoder().decodeStream(input, verify: true, callback: entries.add);
      for (final entry in entries) {
        check();
        if (!entry.isFile || entry.isSymbolicLink || entry.size == 0) continue;
        final parts = _parts(entry.name);
        if (parts.any((part) => part.startsWith('.') || part == '__MACOSX')) {
          continue;
        }
        final path = parts.join('/');
        final lower = path.toLowerCase();
        if (kind == ExportKind.snapchat &&
            parts.any((p) => p.toLowerCase() == 'html')) {
          continue;
        }
        if (lower.endsWith('.json')) {
          if (kind == ExportKind.snapchat && !lower.contains('memories')) {
            continue;
          }
          if (entry.size > 64 * 1024 * 1024) {
            throw const FormatException(
              'Export metadata is too large. Choose a smaller export.',
            );
          }
          index.add(path, entry.content);
        } else if (kind == ExportKind.snapchat && lower.endsWith('.zip')) {
          media.add((entry: entry, path: 'memories/${parts.last}'));
        } else if (TakeoutArchive.isMedia(lower)) {
          media.add((entry: entry, path: path));
        }
      }
    }

    try {
      for (final path in paths) {
        final file = File(path);
        if (path.toLowerCase().endsWith('.json')) {
          if (file.lengthSync() > 64 * 1024 * 1024) {
            throw const FormatException('Metadata file too large.');
          }
          index.add(file.uri.pathSegments.last, file.readAsBytesSync());
        } else {
          scan(file);
        }
      }
      if (media.isEmpty) {
        throw FormatException(
          kind == ExportKind.snapchat
              ? 'No media found. Select a Snapchat Memories export with the downloaded photos and videos, not just the link history.'
              : 'No photos or videos were found in the selected export.',
        );
      }
      final sectionName = kind == ExportKind.googlePhotos
          ? 'google photos'
          : 'memories';
      bool inSection(String path) =>
          path.toLowerCase().split('/').contains(sectionName);
      if (media.any((item) => inSection(item.path))) {
        media.removeWhere((item) => !inSection(item.path));
      }
      if (kind == ExportKind.googlePhotos) {
        index.matchGoogleStems(media.map((item) => item.path));
      }
      int files = 0, dates = 0, locations = 0, companions = 0, unmatched = 0;
      var duplicates = 0;
      final reviewDates = <String>[];
      final today = DateTime.now();
      var datedToday = 0;
      final folder = Directory('$destination/files')..createSync();
      final watch = Stopwatch()..start();
      progress.send((0, media.length));
      final mainSuffix = RegExp(r'[-_]+main\.[^.]+$', caseSensitive: false);
      final overlaySuffix = RegExp(
        r'[-_]+overlay\.[^.]+$',
        caseSensitive: false,
      );
      final mainDates = <String, ExportMetadata?>{};
      ExportMetadata? metadata(ArchiveFile entry, String path) => index.lookup(
        path,
        zipSeconds: entry.lastModTime,
        dosTime: entry.lastModDosTime,
      );
      void rememberMain(ArchiveFile entry, String path) {
        if (mainSuffix.hasMatch(path)) {
          mainDates[path.replaceFirst(mainSuffix, '')] = metadata(entry, path);
        }
      }

      if (kind == ExportKind.snapchat) {
        for (final item in media) {
          rememberMain(item.entry, item.path);
        }
      }
      void prepare(ArchiveFile entry, String path) {
        check();
        final parts = _parts(path);
        // Match sidecars using the full export path before flattening.
        // An overlay PNG may belong to a video. Use its paired main file's
        // history record even when the overlay comes first in the ZIP.
        final base = path.replaceFirst(overlaySuffix, '');
        var data = base != path && mainDates.containsKey(base)
            ? mainDates[base]
            : metadata(entry, path);
        final name = parts.last;
        final dot = name.lastIndexOf('.');
        final collisions = <File>[];
        var target = File('${folder.path}/$name');
        for (var n = 2; target.existsSync(); n++) {
          collisions.add(target);
          target = File(
            '${folder.path}/${name.substring(0, dot)} ($n)${name.substring(dot)}',
          );
        }
        _write(entry, target);
        DateTime? cameraDate;
        if (kind == ExportKind.googlePhotos &&
            (data?.taken == null || data?.taken == data?.added)) {
          cameraDate = originalPhotoDate(target);
          // Equal Takeout clocks are valid. An older camera clock may reveal
          // a scan uploaded later, but a newer edit must not replace Google's
          // original capture time just because the two Google clocks agree.
          if (cameraDate != null &&
              data?.taken != null &&
              cameraDate.isAfter(data!.taken!)) {
            cameraDate = null;
          }
          if (cameraDate != null && data != null) {
            // Keep the original camera tags even when adding GPS or a caption.
            data = ExportMetadata(
              point: data.point,
              description: data.description,
            );
          }
        }
        final capture = cameraDate ?? data?.taken;
        final date = capture ?? entry.lastModDateTime;
        final tagged =
            data != null &&
            (data.taken != null ||
                data.point != null ||
                data.description?.isNotEmpty == true);
        final xmp = tagged && !writeMediaTags(target, data)
            ? metadataXmp(data)
            : null;
        // Takeout often repeats an album photo in a year folder. Only merge
        // copies when their prepared contents and companion metadata agree.
        for (final other in collisions) {
          final companion = File('${other.path}.xmp');
          if ((companion.existsSync() ? companion.readAsStringSync() : null) ==
                  xmp &&
              _identicalFiles(other, target)) {
            target.deleteSync();
            duplicates++;
            return;
          }
        }
        if (capture != null) dates++;
        final local = date.toLocal();
        if (local.year == today.year &&
            local.month == today.month &&
            local.day == today.day) {
          datedToday++;
        }
        // Keep this report outside files/ so it never enters the backup.
        if (capture == null) {
          final reason = data == null
              ? 'No matching metadata; using ZIP date'
              : 'No capture date found; using ZIP date';
          reviewDates.add(
            '${target.uri.pathSegments.last}\t${date.toLocal().toIso8601String().substring(0, 10)} · $reason',
          );
        }
        if (data?.point != null) locations++;
        if (!tagged && cameraDate == null) unmatched++;
        if (xmp != null) {
          File('${target.path}.xmp')
            ..writeAsStringSync(xmp)
            ..setLastModifiedSync(date);
          companions++;
        }
        target.setLastModifiedSync(date);
        files++;
      }

      var done = 0;
      for (final (entry: entry, path: path) in media) {
        check();
        if (path.toLowerCase().endsWith('.zip')) {
          // A Memories export can have one nested ZIP per snap. Keep only
          // one open at a time, even for libraries with thousands of snaps.
          final temp = File('$destination/.snap.zip');
          _write(entry, temp);
          final input = InputFileStream(temp.path);
          try {
            final contents = <ArchiveFile>[];
            ZipDecoder().decodeStream(
              input,
              verify: true,
              callback: contents.add,
            );
            final parts = <({ArchiveFile entry, String path})>[];
            for (final part in contents) {
              if (!part.isFile ||
                  part.isSymbolicLink ||
                  part.size == 0 ||
                  !TakeoutArchive.isMedia(part.name)) {
                continue;
              }
              final name = _parts(part.name).last;
              if (!name.startsWith('.')) {
                final full = '${path.substring(0, path.length - 4)}-$name';
                rememberMain(part, full);
                parts.add((entry: part, path: full));
              }
            }
            for (final part in parts) {
              prepare(part.entry, part.path);
            }
          } finally {
            input.closeSync();
            temp.deleteSync();
          }
        } else {
          prepare(entry, path);
        }
        done++;
        if (watch.elapsedMilliseconds > 200) {
          progress.send((done, media.length));
          watch.reset();
        }
      }
      if (files == 0) {
        throw const FormatException('No matching files in the export.');
      }
      if (reviewDates.isNotEmpty) {
        File(
          '$destination/date-review.txt',
        ).writeAsStringSync(reviewDates.join('\n'));
      }
      return (
        files: files,
        duplicates: duplicates,
        reviewDates: reviewDates.length,
        datedToday: datedToday,
        memories: index.memories,
        datedMemories: index.datedMemories,
        dates: dates,
        locations: locations,
        companions: companions,
        unmatched: unmatched,
        malformed: index.malformed,
      );
    } finally {
      for (final input in inputs) {
        input.closeSync();
      }
    }
  }

  Future<List<String>> dateReview() async {
    final dir = await directory();
    return File('${dir.path}/date-review.txt').readAsLines();
  }

  Future<Map<String, String>> uncertainDates() async {
    final dir = await directory();
    final file = File('${dir.path}/date-review.txt');
    if (!await file.exists()) return const {};
    return {
      for (final line in await file.readAsLines())
        // Previously equal Google clocks were flagged even with a valid date.
        if (!line.endsWith(' · Google capture and upload times match'))
          line.split('\t').first: line.split('\t').last,
    };
  }

  static bool _identicalFiles(File a, File b) {
    final length = a.lengthSync();
    if (length != b.lengthSync()) return false;
    final first = a.openSync();
    RandomAccessFile? second;
    try {
      second = b.openSync();
      while (first.positionSync() < length) {
        if (!listEquals(first.readSync(65536), second.readSync(65536))) {
          return false;
        }
      }
      return true;
    } finally {
      first.closeSync();
      second?.closeSync();
    }
  }

  static void _write(ArchiveFile entry, File file) {
    final output = OutputFileStream(file.path);
    try {
      entry.writeContent(output);
    } finally {
      output.closeSync();
    }
    if (file.lengthSync() != entry.size) {
      throw const FormatException(
        'Incomplete export. Select the original ZIP again.',
      );
    }
  }

  Future<String> _path(List<String> parts) async {
    checkSyncPath(parts);
    return [(await directory()).path, 'files', ...parts].join('/');
  }

  late final Future<Map<String, List<DeviceEntry>>> _index = _scan();
  Future<Map<String, List<DeviceEntry>>> _scan() async {
    final root = await _path(const []);
    return Isolate.run(() => _list(root));
  }

  @override
  Future<List<DeviceEntry>> list(String token, List<String> path) async =>
      (await _index)[path.join('/')] ?? const [];
  static Map<String, List<DeviceEntry>> _list(String root) {
    final result = <String, List<DeviceEntry>>{};
    for (final entity in Directory(
      root,
    ).listSync(recursive: true, followLinks: false)) {
      if (entity is Link) continue;
      final stat = entity.statSync();
      final parts = entity.path.substring(root.length + 1).split('/');
      final name = parts.removeLast();
      result
          .putIfAbsent(parts.join('/'), () => [])
          .add(
            DeviceEntry(
              name,
              entity is Directory,
              stat.size,
              stat.modified.millisecondsSinceEpoch,
            ),
          );
    }
    return result;
  }

  @override
  Future<File> export(
    String token,
    List<String> path,
    DeviceEntry expected,
  ) async {
    final file = File(await _path(path));
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != expected.size ||
        stat.modified.millisecondsSinceEpoch != expected.modified) {
      throw const FormatException('Prepared media changed. Import it again.');
    }
    return file;
  }

  @override
  Future<void> discard(File staged) async {} // Reuse prepared originals on retry.
  @override
  Future<void> clearStaging() async {
    final dir = await directory();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  @override
  Future<SyncConditions> conditions() => device!.conditions();
  @override
  Future<DeviceFolder?> pick() => throw UnsupportedError('Read-only import');
  @override
  Future<File> stage() => throw UnsupportedError('Read-only import');
  @override
  Future<DeviceEntry> import(String token, List<String> path, File staged) =>
      throw UnsupportedError('Read-only import');
}
