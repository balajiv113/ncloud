import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/archive/takeout_archive.dart';

/// Writes a small export ZIP shaped like Google Takeout's, and returns its path.
Future<File> _export(Directory dir) async {
  final archive = Archive()
    ..addFile(ArchiveFile('Takeout/Google Photos/Trips/a.jpg', 3, [1, 2, 3]))
    ..addFile(ArchiveFile('Takeout/Google Photos/Trips/b.MP4', 2, [4, 5]))
    ..addFile(
      ArchiveFile('Takeout/Google Photos/Trips/a.jpg.json', 2, [123, 125]),
    )
    ..addFile(
      ArchiveFile('Takeout/Google Photos/archive_browser.html', 2, [60, 62]),
    )
    ..addFile(ArchiveFile('Takeout/Google Photos/notes.txt', 1, [9]));
  final file = File('${dir.path}/takeout.zip');
  await file.writeAsBytes(ZipEncoder().encode(archive));
  return file;
}

void main() {
  test('only the photos and videos in the export are listed', () async {
    final dir = await Directory.systemTemp.createTemp('takeout');
    addTearDown(() => dir.delete(recursive: true));
    final export = TakeoutArchive.open(await _export(dir));

    final media = export.media();
    expect([for (final m in media) m.name], ['a.jpg', 'b.MP4']);
    expect(media.first.path, ['Takeout', 'Google Photos', 'Trips', 'a.jpg']);
    expect(media.first.size, 3);
  });

  test('a listed item reads back its own bytes', () async {
    final dir = await Directory.systemTemp.createTemp('takeout');
    addTearDown(() => dir.delete(recursive: true));
    final export = TakeoutArchive.open(await _export(dir));

    final item = export.media().last;
    final bytes = [
      for (final chunk in await export.read(item).toList()) ...chunk,
    ];
    expect(Uint8List.fromList(bytes), [4, 5]);
  });

  test('an item that is not in the export cannot be read', () async {
    final dir = await Directory.systemTemp.createTemp('takeout');
    addTearDown(() => dir.delete(recursive: true));
    final export = TakeoutArchive.open(await _export(dir));
    expect(
      () => export.read(
        ArchiveMedia(
          path: const ['missing.jpg'],
          name: 'missing.jpg',
          size: 0,
          modified: DateTime(2026),
        ),
      ),
      throwsStateError,
    );
  });
}
