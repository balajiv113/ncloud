import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:image/image.dart' as image;
import 'package:xml/xml.dart';

import 'export_metadata.dart';

/// Recover the camera clock when Takeout omitted the capture date or supplied
/// the library upload time for both timestamps. Leave the original EXIF and
/// its time zone intact; only the filesystem needs the UTC instant.
DateTime? originalPhotoDate(File file) {
  final ext = file.path.split('.').last.toLowerCase();
  if (!const {'jpg', 'jpeg', 'png'}.contains(ext)) return null;
  final stream = file.openSync();
  try {
    final header = stream.readSync(512 * 1024);
    image.ExifData? exif;
    if (ext == 'png') {
      final view = ByteData.sublistView(header);
      for (var offset = 8; offset + 12 <= header.length;) {
        final end = offset + 12 + view.getUint32(offset);
        if (end > header.length) break;
        if (view.getUint32(offset + 4) == 0x65584966) {
          // eXIf
          exif = image.ExifData.fromInputBuffer(
            image.InputBuffer(
              Uint8List.sublistView(header, offset + 8, end - 4),
            ),
          );
          break;
        }
        offset = end;
      }
    } else {
      exif = image.decodeJpgExif(header);
    }
    if (exif == null) return null;
    final tags = exif.exifIfd;
    for (final (dateTag, zoneTag) in [(0x9003, 0x9011), (0x9004, 0x9012)]) {
      final stamp = tags[dateTag]?.toString().trim() ?? '';
      if (!RegExp(r'^\d{4}:\d{2}:\d{2} \d{2}:\d{2}:\d{2}$').hasMatch(stamp)) {
        continue;
      }
      final zone = tags[zoneTag]?.toString().trim() ?? '';
      final offset = RegExp(r'^[+-]\d\d:\d\d$').hasMatch(zone) ? zone : 'Z';
      final iso = stamp.replaceFirst(':', '-').replaceFirst(':', '-');
      final clock = DateTime.tryParse('${iso}Z');
      if (clock == null ||
          clock.year < 1 ||
          clock.toIso8601String().substring(0, 19) !=
              iso.replaceFirst(' ', 'T')) {
        continue;
      }
      return DateTime.tryParse('$iso$offset');
    }
    return null;
  } on FileSystemException {
    rethrow;
  } on Object {
    // Damaged or truncated optional metadata must not discard the photo.
    return null;
  } finally {
    stream.closeSync();
  }
}

/// Changes only locally extracted copies. Never decode/re-encode pixels or
/// video samples. Unsupported containers get a standard XMP companion.
bool writeMediaTags(File file, ExportMetadata data) {
  final ext = file.path.split('.').last.toLowerCase();
  if (const {'mp4', 'mov', 'm4v', '3gp'}.contains(ext)) {
    return _movie(file, data);
  }
  if (!const {'jpg', 'jpeg', 'png'}.contains(ext) ||
      file.lengthSync() > 48 * 1024 * 1024) {
    return false;
  }
  final bytes = file.readAsBytesSync();
  Uint8List? tagged;
  try {
    if (ext == 'png') {
      tagged = _png(bytes, data);
    } else if (bytes.length > 4 && bytes[0] == 255 && bytes[1] == 216) {
      final exif = image.decodeJpgExif(bytes) ?? image.ExifData();
      _populate(exif, data);
      final buffer = image.OutputBuffer();
      exif.write(buffer);
      if (buffer.length > 65527) return false;
      tagged = image.injectJpgExif(bytes, exif);
    }
  } on Object {
    // An unrecognized or damaged EXIF block mustn't lose the original.
    return false;
  }
  if (tagged == null) return false;
  file.writeAsBytesSync(tagged);
  return true;
}

void _populate(image.ExifData exif, ExportMetadata data) {
  final date = data.taken?.toUtc();
  if (date != null) {
    final iso = date.toIso8601String();
    final stamp =
        '${iso.substring(0, 10).replaceAll('-', ':')} ${iso.substring(11, 19)}';
    exif.imageIfd[0x0132] = image.IfdValueAscii(stamp);
    exif.exifIfd[0x9003] = image.IfdValueAscii(stamp);
    exif.exifIfd[0x9004] = image.IfdValueAscii(stamp);
    for (final tag in [0x9010, 0x9011, 0x9012]) {
      exif.exifIfd[tag] = image.IfdValueAscii('+00:00');
    }
  }
  final caption = data.description;
  if (caption != null && caption.isNotEmpty) {
    exif.imageIfd.imageDescription = caption;
  }
  final geo = data.point;
  if (geo == null) return;
  image.IfdValueRational coordinate(double value) {
    final seconds = (value.abs() * 3600 * 1000000).round();
    return image.IfdValueRational.list([
      image.Rational(seconds ~/ 3600000000, 1),
      image.Rational((seconds ~/ 60000000) % 60, 1),
      image.Rational(seconds % 60000000, 1000000),
    ]);
  }

  final gps = exif.gpsIfd;
  gps[1] = image.IfdValueAscii(geo.latitude < 0 ? 'S' : 'N');
  gps[2] = coordinate(geo.latitude);
  gps[3] = image.IfdValueAscii(geo.longitude < 0 ? 'W' : 'E');
  gps[4] = coordinate(geo.longitude);
  if (geo.altitude case final altitude?) {
    gps[5] = image.IfdByteValue(altitude < 0 ? 1 : 0);
    gps[6] = image.IfdValueRational((altitude.abs() * 100).round(), 100);
  }
}

Uint8List _u32(int n) => (ByteData(4)..setUint32(0, n)).buffer.asUint8List();

Uint8List? _png(Uint8List bytes, ExportMetadata data) {
  if (bytes.length < 45 || latin1.decode(bytes.sublist(1, 4)) != 'PNG') {
    return null;
  }
  final view = ByteData.sublistView(bytes);
  var exif = image.ExifData();
  final rest = BytesBuilder(copy: false);
  for (var i = 33; i < bytes.length;) {
    final end = i + 12 + view.getUint32(i);
    if (end > bytes.length) return null;
    if (latin1.decode(bytes.sublist(i + 4, i + 8)) == 'eXIf') {
      exif = image.ExifData.fromInputBuffer(
        image.InputBuffer(Uint8List.sublistView(bytes, i + 8, end - 4)),
      );
    } else {
      rest.add(Uint8List.sublistView(bytes, i, end));
    }
    i = end;
  }
  _populate(exif, data);
  final buffer = image.OutputBuffer();
  exif.write(buffer);
  final block = Uint8List.fromList([
    ...ascii.encode('eXIf'),
    ...buffer.getBytes(),
  ]);
  return (BytesBuilder(copy: false)
        ..add(bytes.sublist(0, 33))
        ..add(_u32(block.length - 4))
        ..add(block)
        ..add(_u32(getCrc32(block)))
        ..add(rest.takeBytes()))
      .takeBytes();
}

Uint8List _box(String type, Uint8List payload) =>
    (BytesBuilder(copy: false)
          ..add(_u32(payload.length + 8))
          ..add(latin1.encode(type))
          ..add(payload))
        .takeBytes();

// Update the QuickTime header clocks and location without ever loading mdat.
// If moov grows before mdat, replace the old box with free and append the new
// one. Existing chunk offsets then still point at exactly the same samples.
bool _movie(File file, ExportMetadata data) {
  final stream = file.openSync(mode: FileMode.append);
  try {
    final length = stream.lengthSync();
    int? start;
    Uint8List? original;
    for (var pos = 0; pos < length;) {
      stream.setPositionSync(pos);
      final header = stream.readSync(8);
      if (header.length < 8) return false;
      final type = latin1.decode(header.sublist(4));
      final size = ByteData.sublistView(header).getUint32(0);
      final n = size == 1
          ? ByteData.sublistView(stream.readSync(8)).getUint64(0)
          : size;
      if (n < 8 || pos + n > length || type == 'moof') return false;
      if (type == 'moov') {
        if (start != null || size == 1 || n > 16 * 1024 * 1024) return false;
        start = pos;
        original = stream.readSync(n - 8);
      }
      pos += n;
    }
    if (start == null || original == null) return false;
    final seconds = data.taken
        ?.toUtc()
        .difference(DateTime.utc(1904))
        .inSeconds;
    if (seconds != null && (seconds < 0 || seconds > 0xffffffff)) return false;
    final point = data.point;
    final additions = BytesBuilder();
    if (point != null) {
      String signed(double value, int digits) =>
          '${value < 0 ? '-' : '+'}${value.abs().toStringAsFixed(6).padLeft(digits + 7, '0')}';
      final location = ascii.encode(
        '${signed(point.latitude, 2)}${signed(point.longitude, 3)}${point.altitude == null ? '' : signed(point.altitude!, 1)}/',
      );
      additions.add(
        _box(
          '©xyz',
          Uint8List.fromList([0, location.length, 0x15, 0xc7, ...location]),
        ),
      );
    }
    if (data.description?.isNotEmpty == true) {
      final text = utf8.encode(data.description!);
      if (text.length > 65535) return false;
      additions.add(
        _box(
          '©des',
          Uint8List.fromList([
            text.length >> 8,
            text.length & 255,
            0x15,
            0xc7,
            ...text,
          ]),
        ),
      );
    }
    var hasHeader = false;
    Uint8List rewrite(Uint8List bytes, String parent) {
      final out = BytesBuilder(copy: false);
      final view = ByteData.sublistView(bytes);
      for (var i = 0; i < bytes.length;) {
        final n = view.getUint32(i);
        if (n < 8 || i + n > bytes.length) {
          throw const FormatException('Invalid media box');
        }
        final type = latin1.decode(bytes.sublist(i + 4, i + 8));
        final body = Uint8List.sublistView(bytes, i + 8, i + n);
        if (type == 'mvhd' || type == 'tkhd' || type == 'mdhd') {
          if (type == 'mvhd') hasHeader = true;
          if (seconds != null) {
            final clock = ByteData.sublistView(body);
            if (body[0] == 1) {
              clock.setUint64(4, seconds);
              clock.setUint64(12, seconds);
            } else if (body[0] == 0) {
              clock.setUint32(4, seconds);
              clock.setUint32(8, seconds);
            } else {
              throw const FormatException('Unsupported media clock');
            }
          }
        }
        if (type == 'trak' ||
            type == 'mdia' ||
            (parent == 'moov' && type == 'udta')) {
          out.add(_box(type, rewrite(body, type)));
        } else if (parent != 'udta' ||
            !((type == '©xyz' && point != null) ||
                (type == '©des' && data.description?.isNotEmpty == true))) {
          out.add(Uint8List.sublistView(bytes, i, i + n));
        }
        i += n;
      }
      if (parent == 'udta' && additions.isNotEmpty) {
        out.add(additions.takeBytes());
      }
      if (parent == 'moov' && additions.isNotEmpty) {
        out.add(_box('udta', additions.takeBytes()));
      }
      return out.takeBytes();
    }

    final updated = _box('moov', rewrite(original, 'moov'));
    if (!hasHeader) return false;
    if (start + original.length + 8 == length ||
        updated.length == original.length + 8) {
      stream.setPositionSync(start);
      stream.writeFromSync(updated);
      if (updated.length != original.length + 8) {
        stream.truncateSync(start + updated.length);
      }
    } else {
      stream.setPositionSync(start + 4);
      stream.writeFromSync(ascii.encode('free'));
      stream.setPositionSync(length);
      stream.writeFromSync(updated);
    }
    return true;
  } on FormatException {
    return false;
  } on RangeError {
    return false;
  } finally {
    stream.closeSync();
  }
}

String metadataXmp(ExportMetadata data) {
  final xml = XmlBuilder();
  xml.element(
    'x:xmpmeta',
    attributes: {'xmlns:x': 'adobe:ns:meta/'},
    nest: () {
      xml.element(
        'rdf:RDF',
        attributes: {
          'xmlns:rdf': 'http://www.w3.org/1999/02/22-rdf-syntax-ns#',
        },
        nest: () {
          final point = data.point;
          String gps(double value, String positive, String negative) {
            final degrees = value.abs().floor();
            return '$degrees,${((value.abs() - degrees) * 60).toStringAsFixed(7)}${value < 0 ? negative : positive}';
          }

          xml.element(
            'rdf:Description',
            attributes: {
              'rdf:about': '',
              'xmlns:exif': 'http://ns.adobe.com/exif/1.0/',
              'xmlns:dc': 'http://purl.org/dc/elements/1.1/',
              if (data.taken != null)
                'exif:DateTimeOriginal': data.taken!.toUtc().toIso8601String(),
              if (point != null)
                'exif:GPSLatitude': gps(point.latitude, 'N', 'S'),
              if (point != null)
                'exif:GPSLongitude': gps(point.longitude, 'E', 'W'),
              if (data.description != null) 'dc:description': data.description!,
            },
          );
        },
      );
    },
  );
  return xml.buildDocument().toXmlString();
}
