import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;

enum ExportKind {
  googlePhotos('Google Photos'),
  snapchat('Snapchat');

  const ExportKind(this.label);
  final String label;
}

typedef GeoPoint = ({double latitude, double longitude, double? altitude});

class ExportMetadata {
  const ExportMetadata({this.taken, this.added, this.point, this.description});
  final DateTime? taken;

  /// Google library creation is often the upload, not when the shutter fired.
  final DateTime? added;
  final GeoPoint? point;
  final String? description;

  static DateTime? _date(dynamic value) {
    if (value is Map) value = value['timestamp'];
    if (value == null) return null;
    final text = value.toString().trim();
    final n = int.tryParse(text);
    if (n != null) {
      if (n <= 0 || n > 253402300799999) return null;
      return DateTime.fromMillisecondsSinceEpoch(
        n < 100000000000 ? n * 1000 : n,
        isUtc: true,
      );
    }
    final cleaned = text.replaceFirst(
      RegExp(r'\s+UTC$', caseSensitive: false),
      'Z',
    );
    final date = DateTime.tryParse(cleaned);
    if (date == null) return null;
    return date.isUtc
        ? date
        : DateTime.utc(
            date.year,
            date.month,
            date.day,
            date.hour,
            date.minute,
            date.second,
            date.millisecond,
          );
  }

  static GeoPoint? _geo(dynamic value) {
    if (value is String) {
      final coordinates = RegExp(
        r'(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)',
      ).firstMatch(value);
      if (coordinates == null) return null;
      value = {'latitude': coordinates[1], 'longitude': coordinates[2]};
    }
    if (value is! Map) return null;
    final lat = double.tryParse('${value['latitude'] ?? value['Latitude']}');
    final lon = double.tryParse('${value['longitude'] ?? value['Longitude']}');
    final alt = double.tryParse('${value['altitude']}');
    if (lat == null ||
        lon == null ||
        !lat.isFinite ||
        !lon.isFinite ||
        lat.abs() > 90 ||
        lon.abs() > 180 ||
        (lat == 0 && lon == 0)) {
      return null;
    }
    return (
      latitude: lat,
      longitude: lon,
      altitude: alt != null && alt.abs() < 100000 ? alt : null,
    );
  }

  factory ExportMetadata.google(Map row) => ExportMetadata(
    taken: _date(row['photoTakenTime']),
    added: _date(row['creationTime']),
    point: _geo(row['geoData']) ?? _geo(row['geoDataExif']),
    description: row['description'] is String
        ? row['description'] as String
        : null,
  );
  factory ExportMetadata.snap(Map row) => ExportMetadata(
    taken: _date(row['Date'] ?? row['date'] ?? row['Timestamp']),
    point: _geo(row['Location'] ?? row['location']) ?? _geo(row),
    description: row['Caption'] is String ? row['Caption'] as String : null,
  );
}

/// Index sidecars from every ZIP before extracting the first media part. Do not
/// infer matches by archive order or follow download URLs from an export.
class ExportIndex {
  ExportIndex(this.kind);
  final ExportKind kind;
  final _exact = <String, ExportMetadata>{};
  final _aliases = <String, ExportMetadata?>{};
  final _extensionless = <String, ExportMetadata?>{};
  int malformed = 0;
  int memories = 0;
  int datedMemories = 0;
  final _historyFiles = <String>{};

  void _alias(String key, ExportMetadata data) {
    if (key.isEmpty) return;
    _aliases.update(key, (existing) {
      if (identical(existing, data)) return existing;
      // Multiple snaps can have exactly the same timestamp. Their date
      // is still certain, but only retain fields shared by every record.
      if (kind != ExportKind.snapchat ||
          existing == null ||
          data.taken == null ||
          existing.taken != data.taken) {
        return null;
      }
      return ExportMetadata(
        taken: data.taken,
        point: existing.point == data.point ? data.point : null,
        description: existing.description == data.description
            ? data.description
            : null,
      );
    }, ifAbsent: () => data);
  }

  void add(String path, List<int> bytes) {
    try {
      // The same JSON may be present in multiple ZIPs or selected alongside
      // the ZIP that contains it. Do not turn those rows into ambiguous IDs.
      if (kind == ExportKind.snapchat &&
          !_historyFiles.add(sha256.convert(bytes).toString())) {
        return;
      }
      final json = jsonDecode(utf8.decode(bytes));
      if (kind == ExportKind.googlePhotos) {
        if (json is! Map ||
            (!json.containsKey('photoTakenTime') &&
                !json.containsKey('creationTime') &&
                !json.containsKey('geoData') &&
                !json.containsKey('geoDataExif'))) {
          return;
        }
        final data = ExportMetadata.google(json);
        final parent = path.substring(0, path.lastIndexOf('/') + 1);
        // Takeout may shorten the supplemental suffix for long names, and
        // puts duplicate numbers after that suffix rather than before .jpg.
        final stem = path.substring(0, path.length - 5);
        final number = RegExp(r'\(\d+\)$').firstMatch(stem)?[0] ?? '';
        final base = stem.substring(0, stem.length - number.length);
        final suffix = base.substring(base.lastIndexOf('.') + 1).toLowerCase();
        final original =
            suffix.isNotEmpty &&
                'supplemental-metadata'.startsWith(suffix) &&
                base.lastIndexOf('.') > parent.length
            ? '${base.substring(0, base.lastIndexOf('.'))}$number'
            : stem;
        _exact[original] = data;
        final numbered = original.replaceFirstMapped(
          RegExp(r'(\.[^.\/]+)(\(\d+\))$'),
          (m) => '${m[2]}${m[1]}',
        );
        if (numbered != original) _exact[numbered] = data;
        if (json['title'] case final String title when number.isEmpty) {
          _alias('$parent$title', data);
          if (!title.contains('.') &&
              title.isNotEmpty &&
              !title.contains('/')) {
            _extensionless.update(
              '$parent$title',
              (previous) => null,
              ifAbsent: () => data,
            );
          }
        }
        return;
      }
      final rows = json is Map
          ? json['Saved Media'] ?? json['Memories'] ?? json['memories']
          : json;
      if (rows is! List) return;
      for (final row in rows.whereType<Map>()) {
        final data = ExportMetadata.snap(row);
        memories++;
        for (final key in [
          'Filename',
          'File Name',
          'Media ID',
          'Media Id',
          'Media Name',
          'fileName',
          'mediaId',
          'Snap ID',
        ]) {
          if (row[key] case final String id) {
            _alias(id.split('/').last.toLowerCase(), data);
          }
        }
        for (final key in [
          'Media Download Url',
          'Download Link',
          'Media Download URL',
        ]) {
          final uri = Uri.tryParse('${row[key] ?? ''}');
          if (uri == null) continue;
          for (final id in ['sid', 'mid', 'mediaId', 'media_id', 'id']) {
            _alias(uri.queryParameters[id]?.toLowerCase() ?? '', data);
          }
          for (final id in _uuids.allMatches(uri.path)) {
            _alias(id[0]!.toLowerCase(), data);
          }
        }
        final date = data.taken;
        if (date != null) {
          datedMemories++;
          final type = switch ('${row['Media Type'] ?? row['media_type']}'
              .trim()
              .toLowerCase()) {
            'image' || 'photo' => 'image',
            'video' => 'video',
            _ => 'unknown',
          };
          _alias('snap:$type:${date.millisecondsSinceEpoch ~/ 1000}', data);
          _alias('${date.toIso8601String().substring(0, 10)}:$type', data);
        }
      }
    } on FormatException {
      malformed++;
    }
  }

  /// A title without an extension can identify a photo only if both the
  /// sidecar and the media stem are unique in the same export folder.
  void matchGoogleStems(Iterable<String> paths) {
    if (_extensionless.isEmpty) return;
    final unique = <String, String?>{};
    final assigned = <ExportMetadata>{};
    for (final path in paths) {
      if (_exact[path] case final data?) assigned.add(data);
      final dot = path.lastIndexOf('.');
      if (dot <= path.lastIndexOf('/')) continue;
      final stem = path.substring(0, dot);
      if (_extensionless[stem] == null) continue;
      unique.update(stem, (_) => null, ifAbsent: () => path);
    }
    for (final entry in unique.entries) {
      final path = entry.value;
      final data = _extensionless[entry.key];
      if (path != null &&
          data != null &&
          !assigned.contains(data) &&
          !_aliases.containsKey(path)) {
        _aliases[path] = data;
      }
    }
  }

  static final _uuids = RegExp(
    r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}',
    caseSensitive: false,
  );
  ExportMetadata? lookup(String path, {int? zipSeconds, int? dosTime}) {
    if (kind == ExportKind.googlePhotos) return _exact[path] ?? _aliases[path];
    final filename = path.split('/').last.toLowerCase();
    final stem = filename
        .replaceFirst(RegExp(r'\.[^.]+$'), '')
        .replaceFirst(RegExp(r'[-_]+(main|overlay)$'), '');
    final bare = stem.replaceFirst(RegExp(r'^\d{4}-\d{2}-\d{2}[-_]'), '');
    for (final id in [
      filename,
      stem,
      bare,
      for (final id in _uuids.allMatches(path)) id[0]!.toLowerCase(),
    ]) {
      if (_aliases.containsKey(id)) return _aliases[id];
    }
    final day = RegExp(r'^\d{4}-\d\d-\d\d').firstMatch(filename)?[0];
    final type = RegExp(r'\.(mov|mp4|m4v|webm|3gp|avi|mkv)$').hasMatch(filename)
        ? 'video'
        : 'image';
    // Bundled Snapchat exports may omit every identifier from Saved Media.
    // DOS stores wall time in two-second increments. Some exporters write
    // UTC into that field; others provide an absolute Unix timestamp.
    final clocks = <int>{?zipSeconds};
    if (dosTime != null && dosTime > 0) {
      clocks.add(
        DateTime.utc(
              1980 + (dosTime >> 25),
              (dosTime >> 21) & 15,
              (dosTime >> 16) & 31,
              (dosTime >> 11) & 31,
              (dosTime >> 5) & 63,
              (dosTime & 31) * 2,
            ).millisecondsSinceEpoch ~/
            1000,
      );
    }
    for (final kind in [type, 'unknown']) {
      for (var distance = 0; distance <= 2; distance++) {
        ExportMetadata? match;
        for (final clock in clocks) {
          for (final second in [
            clock - distance,
            if (distance != 0) clock + distance,
          ]) {
            final key = 'snap:$kind:$second';
            if (!_aliases.containsKey(key)) continue;
            final candidate = _aliases[key];
            if (candidate == null) return null;
            if (day != null &&
                !candidate.taken!.toIso8601String().startsWith(day)) {
              continue;
            }
            if (match != null && match != candidate) return null;
            match = candidate;
          }
        }
        if (match != null) return match;
      }
    }
    // Never pair a busy day by file order: that can swap GPS coordinates.
    return day == null ? null : _aliases['$day:$type'];
  }
}
