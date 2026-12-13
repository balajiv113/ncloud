import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';

import '../platform/folder_access.dart';
import 'export_metadata.dart';
import 'takeout_archive.dart';

/// Read ZIP directories without decompressing any media. A generic album
/// ZIP is not enough evidence to choose a metadata parser.
typedef ExportSelection = ({
  ExportKind? kind,
  List<String> paths,
  int bytes,
  int? available,
});

Future<ExportSelection?> pickPhotoExport() async {
  final picked = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: const ['zip', 'json'],
  );
  if (picked.isEmpty) return null;
  final paths = picked.map((file) => file.path).nonNulls.toList();
  if (paths.length != picked.length) {
    throw const FormatException(
      'Save all parts on the phone before importing.',
    );
  }
  final info = await inspectExport(paths);
  final free = Platform.isIOS || Platform.isAndroid
      ? await NativeFolderAccess.channel.invokeMethod<int>('importFreeBytes')
      : null;
  return (kind: info.kind, paths: paths, bytes: info.bytes, available: free);
}

Future<({ExportKind? kind, int bytes})> inspectExport(
  List<String> paths,
) => Isolate.run(() {
  var google = false, snap = false, bytes = 0;
  final googleSidecar = RegExp(r'\.(jpe?g|png|mov|mp4|heic)\.json$');
  final snapMedia = RegExp(r'\d{4}-\d\d-\d\d_.+-(main|overlay)\.');
  for (final path in paths) {
    if (path.toLowerCase().endsWith('.json')) {
      if (path.toLowerCase().endsWith('memories_history.json')) snap = true;
      continue;
    }
    final input = InputFileStream(path);
    try {
      final directory = ZipDirectory();
      for (final header in directory.headers(
        input,
        verify: true,
        files: false,
      )) {
        final name = header.filename.toLowerCase().replaceAll('\\', '/');
        if (name.startsWith('__macosx/') || name.endsWith('/')) continue;
        if ('/$name'.contains('/google photos/') ||
            name.endsWith('.supplemental-metadata.json') ||
            googleSidecar.hasMatch(name)) {
          google = true;
        } else if (name.endsWith('memories_history.json') ||
            name.startsWith('memories/') ||
            snapMedia.hasMatch(name)) {
          snap = true;
        }
        if (TakeoutArchive.isMedia(name) || name.endsWith('.zip')) {
          bytes += header.uncompressedSize;
        }
      }
      if (directory.filePosition < 0) {
        throw const FormatException(
          'This ZIP is incomplete. Download it again.',
        );
      }
    } finally {
      input.closeSync();
    }
  }
  if (google && snap) {
    throw const FormatException(
      'Choose one export at a time. Keep Snapchat and Google Photos parts separate.',
    );
  }
  if (bytes == 0) {
    throw const FormatException(
      'Select the ZIP parts containing the photos and videos. A history or link list alone has no media.',
    );
  }
  return (
    kind: google
        ? ExportKind.googlePhotos
        : snap
        ? ExportKind.snapchat
        : null,
    bytes: bytes,
  );
});
