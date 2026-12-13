import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:ncloud/features/backup/archive/export_metadata.dart';
import 'package:ncloud/features/backup/archive/export_selection.dart';
import 'package:ncloud/features/backup/archive/media_tags.dart';
import 'package:ncloud/features/backup/archive/prepared_import.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';
import 'package:ncloud/models.dart' show CloudFile;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../nextcloud_client_test.dart' show account;
import '../../support/backup_fakes.dart';

void main() {
  sqfliteFfiInit();
  late Directory base;
  late FakeServer server;
  late BackupController sync;
  final taken = DateTime.utc(2020, 4, 5, 6, 7, 8);
  final jpeg = image.encodeJpg(
    image.Image(width: 8, height: 4)..exif.imageIfd.orientation = 6,
  );
  List<int> json(Object data) => utf8.encode(jsonEncode(data));
  String zip(String name, Map<String, List<int>> entries) {
    final contents = Archive();
    for (final entry in entries.entries) {
      contents.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return (File(
      '${base.path}/$name.zip',
    )..writeAsBytesSync(ZipEncoder().encode(contents))).path;
  }

  setUp(() async {
    base = await Directory.systemTemp.createTemp('ncloud-import');
    server = FakeServer();
    sync = BackupController(
      client: server,
      access: FakeDevice(base),
      account: () => account,
      importBase: base,
      journal: SyncJournal(
        path: '${base.path}/journal.db',
        factory: databaseFactoryFfi,
      ),
    );
    await sync.load();
  });
  tearDown(() async {
    await sync.journal.close();
    sync.dispose();
    await base.delete(recursive: true);
  });

  test(
    'one export source recognizes multipart exports, rejects mixed providers and estimates unpacking space',
    () async {
      final google = zip('google', {
        'Takeout/Google Photos/Trip/image.jpg': jpeg,
      });
      final snap = zip('snap', {
        'json/memories_history.json': json({'Saved Media': []}),
      });
      final media = zip('generic', {'photo.jpg': jpeg});
      expect((await inspectExport([google])).kind, ExportKind.googlePhotos);
      expect((await inspectExport([media, snap])), (
        kind: ExportKind.snapchat,
        bytes: jpeg.length,
      ));
      expect((await inspectExport([media])).kind, isNull);
      await expectLater(inspectExport([snap, google]), throwsFormatException);
      await expectLater(inspectExport([snap]), throwsFormatException);
    },
  );

  test(
    'back up all skips one-time imports and a failed import can be retried',
    () async {
      final path = zip('google', {'photo.jpg': jpeg});
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      await sync.runAll();
      expect(server.uploads, 0);
      server.beforeUpload = (_, _) => throw const FormatException('Failed');
      await sync.run(rule);
      final dir = await PreparedImport(rule.id, base: base).directory();
      expect(File('${dir.path}/files/photo.jpg').existsSync(), isTrue);
      server.beforeUpload = null;
      await sync.retryFailed(rule);
      expect(server.uploads, 1);
      expect(Directory('${dir.path}/files').existsSync(), isFalse);
      expect(File(path).existsSync(), isTrue);
      expect((await sync.checkImportDates(rule)).checked, 1);
    },
  );

  test(
    'cancelling local preparation creates no job, and startup removes only orphaned workspaces',
    () async {
      final path = zip('cancel', {'photo.jpg': jpeg});
      final preparing = sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      final failure = expectLater(preparing, throwsFormatException);
      await sync.cancelImport();
      await failure;
      expect(sync.pairs, isEmpty);
      expect(server.uploads, 0);
      expect(sync.busy, isFalse);
      expect(File(path).existsSync(), isTrue);
      final orphan = await PreparedImport('a' * 32, base: base).directory();
      final saved = await PreparedImport('b' * 32, base: base).directory();
      for (final dir in [orphan, saved]) {
        await dir.create(recursive: true);
        await File('${dir.path}/.preparing').create();
      }
      await PreparedImport.recover(base, (id) async => id == 'b' * 32);
      expect(orphan.existsSync(), isFalse);
      expect(saved.existsSync(), isTrue);
    },
  );

  test(
    'Google split archives restore EXIF before preview, preserve orientation and upload through folder receipts',
    () async {
      const name = 'Takeout/Google Photos/Trips/photo.jpg';
      final first = zip('one', {name: jpeg});
      final second = zip('two', {
        '$name.supplemental-metadata.json': json({
          'title': 'photo.jpg',
          'photoTakenTime': {
            'timestamp': '${taken.millisecondsSinceEpoch ~/ 1000}',
          },
          'geoData': {'latitude': 0, 'longitude': 0},
          'geoDataExif': {
            'latitude': 12.5,
            'longitude': -72.125,
            'altitude': 25,
          },
          'description': 'Travel',
        }),
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [first, second],
        destination: const ['Photos', 'Vacation'],
      );
      final preview = await sync.preview(rule);
      expect(preview.toUpload, 1);
      expect(preview.oldest!.toUtc(), taken);
      expect(server.uploads, 0);
      final dir = await PreparedImport(rule.id, base: base).directory();
      final file = File('${dir.path}/files/photo.jpg');
      final tags = image.decodeJpgExif(await file.readAsBytes())!;
      expect(tags.imageIfd.orientation, 6);
      expect(tags.imageIfd.imageDescription, 'Travel');
      expect(tags.exifIfd[0x9003].toString(), '2020:04:05 06:07:08');
      expect(tags.gpsIfd[2]!.toDouble(1), 30);
      expect(tags.gpsIfd.gpsLongitudeRef, 'W');
      expect(tags.gpsIfd[6]!.toDouble(), 25);
      await sync.run(rule);
      expect(sync.error, isNull);
      expect(server.uploadLog.single.path, ['Photos', 'Vacation', 'photo.jpg']);
      expect(server.uploadLog.single.modified!.toUtc(), taken);
      final stored = server.files.values.single;
      final later = DateTime.utc(2026, 12, 13);
      CloudFile conflict(String revision) => CloudFile(
        path: server.uploadLog.single.path,
        name: 'photo.jpg',
        isDirectory: false,
        modified: taken,
        taken: later,
        size: stored.size,
        etag: revision,
      );
      final corrected = await sync.restoreImportDates(account, [
        conflict(stored.etag),
        conflict('replacement').atPath(['Elsewhere', 'photo.jpg']),
      ]);
      expect(corrected.first.timelineDate, taken);
      expect(corrected.last.timelineDate, later);
      expect(
        (await sync.restoreImportDates(account, [
          conflict('replacement'),
        ])).single.timelineDate,
        later,
      );
      expect(file.existsSync(), isFalse);
      final finished = sync.results[rule.id]!['finished'];
      await sync.run((await sync.journal.pair(rule.id))!);
      await sync.runAll();
      expect(server.uploads, 1);
      expect(sync.results[rule.id]!['finished'], finished);
      await sync.forget(rule);
      expect(dir.existsSync(), isFalse);
      expect(File(first).existsSync(), isTrue);
      expect(server.files, hasLength(1));
    },
  );

  test(
    'Snapchat matches the media id even when same-day history is in a different order',
    () async {
      final zipPath = zip('memories', {
        'memories/2020-04-05_abc-main.jpg': jpeg,
        'json/memories_history.json': json({
          'Saved Media': [
            {
              'Media Type': 'Image',
              'Media ID': 'other',
              'Date': '2020-04-05 10:00:00 UTC',
            },
            {
              'Media Type': 'Image',
              'Media Download Url': 'https://example.invalid/?sid=abc',
              'Date': '2020-04-05 06:07:08 UTC',
              'Location': 'Latitude, Longitude: -37.25, 140.5',
            },
          ],
        }),
        'html/icon.png': [1, 2],
      });
      final rule = await sync.prepareExport(ExportKind.snapchat, [
        zipPath,
      ], destination: const []);
      await sync.run(rule);
      expect(server.uploadLog.single.modified!.toUtc(), taken);
      final tags = image.decodeJpgExif(
        Uint8List.fromList(server.files.values.single.bytes),
      )!;
      expect(tags.gpsIfd.gpsLatitudeRef, 'S');
      expect(tags.gpsIfd[4]!.toDouble(), 140);
    },
  );

  test(
    'link-only and unsafe exports leave no ready rule or staged originals',
    () async {
      for (final entries in [
        {
          'json/memories_history.json': json({'Saved Media': []}),
        },
        {'../outside.jpg': jpeg},
      ]) {
        await expectLater(
          sync.prepareExport(ExportKind.snapchat, [
            zip('invalid', entries),
          ], destination: const []),
          throwsA(isA<FormatException>()),
        );
      }
      expect(sync.pairs, isEmpty);
      expect(sync.busy, isFalse);
      expect(Directory('${base.path}/media-imports').listSync(), isEmpty);
    },
  );

  test(
    'nested Memories keep each main image and overlay with its own date',
    () async {
      final inner = File(
        zip('snap', {
          'main.jpg': jpeg,
          'overlay.png': image.encodePng(image.Image(width: 8, height: 4)),
        }),
      ).readAsBytesSync();
      final outer = zip('export', {
        'memories/abc.zip': inner,
        'memories/def.zip': inner,
        'json/memories_history.json': json({
          'Saved Media': [
            {'Media ID': 'abc', 'Date': '2020-04-05 06:07:08 UTC'},
            {'Media ID': 'def', 'Date': '2020-04-06 06:07:08 UTC'},
          ],
        }),
      });
      final rule = await sync.prepareExport(
        ExportKind.snapchat,
        [outer],
        destination: const ['Memories'],
      );
      await sync.run(rule);
      expect(server.uploadLog, hasLength(4));
      for (final file in server.uploadLog) {
        expect(
          file.modified!.toUtc(),
          file.path.last.startsWith('abc')
              ? taken
              : taken.add(const Duration(days: 1)),
        );
      }
    },
  );

  test(
    'flattening merges identical year copies and preserves different same-name photos',
    () async {
      final path = zip('years', {
        'Takeout/Google Photos/Photos from 2021/a.jpg': jpeg,
        'Takeout/Google Photos/Trips/a.jpg': jpeg,
        'Takeout/Google Photos/Photos from 2022/a.jpg': image.encodeJpg(
          image.Image(width: 24, height: 24),
        ),
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      final saved = (await sync.journal.pair(rule.id))!;
      expect(saved.cloudRoot, ['Backup']);
      await sync.run(saved);
      expect(
        server.uploadLog.map((e) => e.path.join('/')),
        unorderedEquals(['Backup/a.jpg', 'Backup/a (2).jpg']),
      );
    },
  );

  test(
    'equal 2013 Takeout timestamps beat newer EXIF and match extensionless sidecars',
    () async {
      final recent = image.Image(width: 12, height: 12);
      recent.exif.exifIfd[0x9003] = image.IfdValueAscii('2026:12:13 12:00:00');
      final date = {
        'timestamp': '1387110385',
        'formatted': 'Dec 15, 2013, 12:26:25 PM UTC',
      };
      final metadata = json({
        'title': '2013-12-15',
        'creationTime': date,
        'photoTakenTime': date,
        'geoData': {'latitude': 0.0, 'longitude': 0.0, 'altitude': 0.0},
      });
      final path = zip('2013', {
        'Photos/2013-01-01.jpg': image.encodeJpg(recent),
        'Photos/2013-01-01.jpg.supplemental-metadata.json': metadata,
        'Album/2013-12-15.JPG': jpeg,
        'Album/2013-12-15.json': metadata,
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      await sync.run(rule);
      expect(server.uploadLog, hasLength(2));
      for (final upload in server.uploadLog) {
        expect(
          upload.modified!.toUtc(),
          DateTime.utc(2013, 12, 15, 12, 26, 25),
          reason: upload.path.last,
        );
        final exif = image.decodeJpgExif(
          Uint8List.fromList(server.files[upload.path.join('/')]!.bytes),
        )!;
        expect(exif.exifIfd[0x9003].toString(), '2013:12:15 12:26:25');
        expect(exif.gpsIfd[2], isNull);
      }
      expect(sync.results[rule.id]?['reviewDates'], 0);
    },
  );

  test(
    'extensionless titles do not transfer dates to another photo or video',
    () {
      final index = ExportIndex(ExportKind.googlePhotos);
      final info = json({
        'title': '2013-12-15',
        'photoTakenTime': {'timestamp': '1387110385'},
      });
      index.add('A/2013-12-15.json', info);
      index.add('B/other.jpg.json', info);
      index.matchGoogleStems([
        'A/2013-12-15.jpg',
        'A/2013-12-15.mov',
        'B/other.jpg',
        'B/2013-12-15.jpg',
      ]);
      expect(index.lookup('A/2013-12-15.jpg'), isNull);
      expect(index.lookup('A/2013-12-15.mov'), isNull);
      expect(index.lookup('B/2013-12-15.jpg'), isNull);
      expect(index.lookup('B/other.jpg')?.taken?.year, 2013);
    },
  );

  test(
    'a recent Google upload does not replace an older EXIF capture date',
    () async {
      final original = image.Image(width: 8, height: 4);
      original.exif.exifIfd[0x9003] = image.IfdValueAscii(
        '2012:07:14 08:30:00',
      );
      original.exif.exifIfd[0x9011] = image.IfdValueAscii('+05:30');
      final bytes = image.encodeJpg(original);
      final uploaded = {
        'timestamp': '${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
      };
      final path = zip('recent', {
        for (final name in ['missing', 'created', 'same', 'edited'])
          '$name.jpg': bytes,
        for (final name in ['created', 'same', 'edited'])
          '$name.jpg.supplemental-metadata.json': json({
            'creationTime': uploaded,
            if (name == 'same') 'photoTakenTime': uploaded,
            if (name == 'edited')
              'photoTakenTime': {
                'timestamp': '${taken.millisecondsSinceEpoch ~/ 1000}',
              },
            'geoData': {'latitude': 12.5, 'longitude': 72.25},
            'description': name,
          }),
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      await sync.run(rule);
      expect(server.uploadLog, hasLength(4));
      for (final upload in server.uploadLog) {
        final edited = upload.path.last == 'edited.jpg';
        expect(
          upload.modified!.toUtc(),
          edited ? taken : DateTime.utc(2012, 7, 14, 3),
          reason: upload.path.last,
        );
        final tags = image.decodeJpgExif(
          Uint8List.fromList(server.files[upload.path.join('/')]!.bytes),
        )!;
        expect(
          tags.exifIfd[0x9003].toString(),
          edited ? '2020:04:05 06:07:08' : '2012:07:14 08:30:00',
        );
        if (!edited) expect(tags.exifIfd[0x9011].toString(), '+05:30');
        if (upload.path.last != 'missing.jpg') {
          expect(tags.gpsIfd[2]!.toDouble(1), 30);
        }
      }
    },
  );

  test(
    'undated files are listed locally and an upload time alone never becomes EXIF',
    () async {
      final path = zip('undated', {
        'scan.jpg': jpeg,
        'scan.jpg.json': json({
          'creationTime': {'timestamp': '1700000000'},
        }),
        'missing.jpg': image.encodeJpg(image.Image(width: 9, height: 8)),
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      final report = await PreparedImport(rule.id, base: base).dateReview();
      expect(report, hasLength(2));
      expect(report.first, contains('No capture date found'));
      expect(report.last, contains('No matching metadata'));
      expect(sync.results[rule.id]?['reviewDates'], 2);
      await sync.run(rule);
      expect(server.uploads, 2);
      expect(server.files['Backup/scan.jpg']!.bytes, jpeg);
    },
  );

  test(
    'Google duplicate numbers after a shortened supplemental suffix keep distinct capture dates',
    () async {
      const name = 'Takeout/Google Photos/Photos from 2020/long-file-name';
      final path = zip('duplicates', {
        '$name.jpg': jpeg,
        '$name(1).jpg': jpeg,
        for (final suffix in ['', '(1)'])
          '$name.jpg.supplemental-met$suffix.json': json({
            'title': 'long-file-name.jpg',
            'photoTakenTime': {
              'timestamp': suffix.isEmpty ? '1577836800' : '1577923200',
            },
            'creationTime': {'timestamp': '1700000000'},
          }),
      });
      final rule = await sync.prepareExport(
        ExportKind.googlePhotos,
        [path],
        destination: const ['Backup'],
      );
      await sync.run(rule);
      expect(
        {
          for (final upload in server.uploadLog)
            upload.path.last: upload.modified!.toUtc(),
        },
        {
          'long-file-name.jpg': DateTime.utc(2020),
          'long-file-name(1).jpg': DateTime.utc(2020, 1, 2),
        },
      );
    },
  );

  test(
    'Snapchat bundled ZIP matches same-day ID-less records by ZIP clock across separate parts',
    () async {
      final archive = Archive();
      for (final hour in [9, 6]) {
        final name = 'memories/2020-04-05_${hour}_-main.jpg';
        archive.addFile(
          ArchiveFile(name, jpeg.length, jpeg)
            ..lastModTime =
                DateTime.utc(2020, 4, 5, hour, 7, 8).millisecondsSinceEpoch ~/
                1000,
        );
      }
      final media = File('${base.path}/media.zip')
        ..writeAsBytesSync(ZipEncoder().encode(archive));
      final history = json({
        'Saved Media': [
          for (final hour in [6, 9])
            {
              'Date': '2020-04-05 0$hour:07:09 UTC',
              'Media Type': 'Image',
              'Location': 'Latitude, Longitude: $hour.5, 73.5',
              'Download Link': 'N/A',
            },
        ],
      });
      final info = zip('history', {'json/memories_history.json': history});
      final rule = await sync.prepareExport(
        ExportKind.snapchat,
        [media.path, info],
        destination: const ['Backup'],
      );
      expect(
        sync.results[rule.id]?['importSummary'],
        contains('2 dates restored'),
      );
      await sync.run(rule);
      expect(server.uploads, 2);
      for (final upload in server.uploadLog) {
        final hour = upload.path.last.contains('_6_') ? 6 : 9;
        expect(upload.modified!.toUtc(), DateTime.utc(2020, 4, 5, hour, 7, 9));
        final tags = image.decodeJpgExif(
          Uint8List.fromList(server.files[upload.path.join('/')]!.bytes),
        )!;
        expect(tags.gpsIfd[2]!.toDouble(), hour);
        expect(tags.exifIfd[0x9003].toString(), '2020:04:05 0$hour:07:09');
      }
    },
  );

  test(
    'Snapchat reports absent history and never guesses between equally close records',
    () async {
      final input = zip('no-history', {
        'memories/2020-04-05_abc-main.jpg': jpeg,
      });
      final rule = await sync.prepareExport(
        ExportKind.snapchat,
        [input],
        destination: const ['Backup'],
      );
      expect(
        sync.results[rule.id]?['importSummary'],
        contains('No Snapchat history records'),
      );
      final index = ExportIndex(ExportKind.snapchat);
      index.add(
        'memories_history.json',
        json({
          'Saved Media': [
            for (final second in ['07', '09'])
              {'Date': '2020-04-05 06:07:$second UTC', 'Media Type': 'Image'},
          ],
        }),
      );
      expect(
        index.lookup(
          '2020-04-05_abc-main.jpg',
          zipSeconds: taken.millisecondsSinceEpoch ~/ 1000,
        ),
        isNull,
      );
    },
  );

  test(
    'Snapchat records sharing a second keep their date but not conflicting locations',
    () {
      final index = ExportIndex(ExportKind.snapchat);
      index.add(
        'json/memories_history.json',
        json({
          'Saved Media': [
            for (final lat in [12, 13])
              {
                'Date': '2020-04-05 06:07:08 UTC',
                'Media Type': 'Image',
                'Location': 'Latitude, Longitude: $lat, 72',
                'Download Link': '',
                'Media Download Url': '',
              },
          ],
        }),
      );
      final data = index.lookup(
        '2020-04-05_abc-main.jpg',
        zipSeconds: taken.millisecondsSinceEpoch ~/ 1000,
      );
      expect(data?.taken, taken);
      expect(data?.point, isNull);
    },
  );

  test('PNG gets an EXIF chunk with intact image data', () {
    final file = File('${base.path}/image.png')
      ..writeAsBytesSync(image.encodePng(image.Image(width: 13, height: 7)));
    expect(writeMediaTags(file, ExportMetadata(taken: taken)), isTrue);
    final data = file.readAsBytesSync();
    expect(latin1.decode(data), contains('2020:04:05 06:07:08'));
    expect(image.decodePng(data)!.width, 13);
    expect(originalPhotoDate(file), taken);
  });

  test('video creation time and ISO 6709 location survive decoding', () async {
    final path = '${base.path}/clip.mp4';
    final made = await Process.run('ffmpeg', [
      '-loglevel',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=blue:size=48x48:duration=1',
      '-movflags',
      '+faststart',
      path,
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    expect(
      writeMediaTags(
        File(path),
        ExportMetadata(
          taken: taken,
          point: (latitude: 37.123, longitude: -122.456, altitude: null),
        ),
      ),
      isTrue,
    );
    final probe = await Process.run('ffprobe', [
      '-v',
      'error',
      '-show_entries',
      'format_tags:stream_tags',
      '-of',
      'json',
      path,
    ]);
    expect(probe.stdout, contains('2020-04-05T06:07:08'));
    expect(probe.stdout, contains('+37.123000-122.456000'));
    final playback = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-i',
      path,
      '-f',
      'null',
      '-',
    ]);
    expect(playback.exitCode, 0, reason: '${playback.stderr}');
    expect(playback.stderr, isEmpty);
  }, skip: !const bool.fromEnvironment('VERIFY_MEDIA'));
}
