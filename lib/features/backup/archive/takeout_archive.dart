import 'dart:io';

import 'package:archive/archive_io.dart';

/// One photo or video inside a Google Takeout (or similar) export.
class ArchiveMedia {
  const ArchiveMedia({
    required this.path,
    required this.name,
    required this.size,
    required this.modified,
  });

  /// The path inside the archive, with `/` separators.
  final List<String> path;
  final String name;
  final int size;
  final DateTime modified;
}

/// Reads the photos and videos from an export ZIP. Only media files are listed:
/// the export's metadata, albums' JSON files, and any other files are skipped,
/// and the ZIP itself is never uploaded.
class TakeoutArchive {
  TakeoutArchive._(this._archive);

  final Archive _archive;

  static const _imageExtensions = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'heic',
    'heif',
    'webp',
    'bmp',
    'tif',
    'tiff',
    'dng',
    'raw',
    'cr2',
    'nef',
    'arw',
  };
  static const _videoExtensions = {
    'mp4',
    'mov',
    'm4v',
    'avi',
    'mkv',
    '3gp',
    'webm',
  };

  /// Opens the export at [file].
  static TakeoutArchive open(File file) =>
      TakeoutArchive._(ZipDecoder().decodeStream(InputFileStream(file.path)));

  /// Every photo and video in the export, in the order the archive lists them.
  List<ArchiveMedia> media() => [
    for (final entry in _archive)
      if (entry.isFile && _isMedia(entry.name))
        ArchiveMedia(
          path: entry.name.split('/'),
          name: entry.name.split('/').last,
          size: entry.size,
          modified: entry.lastModDateTime,
        ),
  ];

  /// The bytes of [item], as a stream.
  Stream<List<int>> read(ArchiveMedia item) {
    final entry = _archive.findFile(item.path.join('/'));
    if (entry == null) {
      throw StateError('${item.path.join('/')} is not in the export.');
    }
    return Stream.value(entry.content as List<int>);
  }

  static bool _isMedia(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    final extension = name.substring(dot + 1).toLowerCase();
    return _imageExtensions.contains(extension) ||
        _videoExtensions.contains(extension);
  }
}
