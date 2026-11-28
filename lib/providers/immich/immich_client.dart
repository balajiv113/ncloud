import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// One month of the Immich timeline, in newest-first order. The server sends
/// these as parallel columns; each list here is one column.
class ImmichBucket {
  const ImmichBucket({
    required this.timeBucket,
    required this.ids,
    this.isImage = const [],
    this.isFavorite = const [],
    this.fileCreatedAt = const [],
  });

  final String timeBucket;
  final List<String> ids;
  final List<bool> isImage;
  final List<bool> isFavorite;
  final List<String> fileCreatedAt;
}

/// The Immich API calls the adapter makes, authenticated with an API key. Only
/// the calls ncloud needs are here; each returns what the server sent.
class ImmichClient {
  ImmichClient({
    required Uri server,
    required this.apiKey,
    http.Client? transport,
  }) : _base = server.replace(
         path: '${server.path.replaceAll(RegExp(r'/+$'), '')}/api',
       ),
       _transport = transport ?? http.Client();

  final Uri _base;
  final String apiKey;
  final http.Client _transport;

  Map<String, String> get _headers => {'x-api-key': apiKey};

  void close() => _transport.close();

  Future<bool> ping() async {
    final response = await _transport.get(
      _base.replace(path: '${_base.path}/server/ping'),
      headers: _headers,
    );
    return response.statusCode == 200;
  }

  /// The timeline's months, newest first, with the count of each.
  Future<List<({String timeBucket, int count})>> timelineBuckets() async {
    final body = await _json('/timeline/buckets', {'size': 'MONTH'});
    return [
      for (final bucket in body as List<dynamic>)
        (
          timeBucket: (bucket as Map<String, dynamic>)['timeBucket'] as String,
          count: bucket['count'] as int,
        ),
    ];
  }

  /// The assets in one month, newest first. The server sends columns; they are
  /// read back into rows of ids.
  Future<ImmichBucket> timelineBucket(String timeBucket) async {
    final body =
        await _json('/timeline/bucket', {
              'timeBucket': timeBucket,
              'size': 'MONTH',
            })
            as Map<String, dynamic>;
    List<T> column<T>(String name) => [
      for (final value in (body[name] as List<dynamic>? ?? const []))
        value as T,
    ];
    return ImmichBucket(
      timeBucket: timeBucket,
      ids: column<String>('id'),
      isImage: column<bool>('isImage'),
      isFavorite: column<bool>('isFavorite'),
      fileCreatedAt: column<String>('fileCreatedAt'),
    );
  }

  /// The signed-in user, as the server sends them.
  Future<Map<String, dynamic>> me() async =>
      await _json('/users/me', const {}) as Map<String, dynamic>;

  /// One asset's details, as the server sends them.
  Future<Map<String, dynamic>> asset(String id) async =>
      await _json('/assets/$id', const {}) as Map<String, dynamic>;

  /// Sets or clears the favorite flag on [ids].
  Future<void> setFavorite(List<String> ids, {required bool value}) async {
    await _send('PUT', '/assets', {'ids': ids, 'isFavorite': value});
  }

  /// Moves [ids] to the server's trash.
  Future<void> trash(List<String> ids) async {
    await _send('DELETE', '/assets', {'ids': ids, 'force': false});
  }

  /// The URL of an asset's original, for a player that sends the API key.
  Uri originalUri(String id) => _uri('/assets/$id/original', const {});

  /// The API key header, for players and downloads that need it.
  Map<String, String> get authHeaders => _headers;

  Future<void> _send(
    String method,
    String path,
    Map<String, dynamic> body,
  ) async {
    final request = http.Request(method, _uri(path, const {}))
      ..headers.addAll(_headers)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(body);
    final response = await http.Response.fromStream(
      await _transport.send(request),
    );
    if (response.statusCode < 200 || response.statusCode > 299) {
      throw ImmichException(response.statusCode, path);
    }
  }

  Future<Uint8List> thumbnail(String id) =>
      _bytes('/assets/$id/thumbnail', {'size': 'thumbnail'});

  Future<Uint8List> original(String id) => _bytes('/assets/$id/original', {});

  /// Uploads a file. [deviceAssetId] must be unique per device and file so the
  /// server can tell repeated uploads apart.
  Future<String> upload({
    required String deviceAssetId,
    required String deviceId,
    required DateTime created,
    required DateTime modified,
    required String filename,
    required Uint8List bytes,
  }) async {
    final request =
        http.MultipartRequest(
            'POST',
            _base.replace(path: '${_base.path}/assets'),
          )
          ..headers.addAll(_headers)
          ..fields['deviceAssetId'] = deviceAssetId
          ..fields['deviceId'] = deviceId
          ..fields['fileCreatedAt'] = created.toUtc().toIso8601String()
          ..fields['fileModifiedAt'] = modified.toUtc().toIso8601String()
          ..files.add(
            http.MultipartFile.fromBytes(
              'assetData',
              bytes,
              filename: filename,
            ),
          );
    final response = await http.Response.fromStream(
      await _transport.send(request),
    );
    if (response.statusCode != 201 && response.statusCode != 200) {
      throw ImmichException(response.statusCode, 'upload');
    }
    return (jsonDecode(response.body) as Map<String, dynamic>)['id'] as String;
  }

  Future<dynamic> _json(String path, Map<String, String> query) async {
    final response = await _transport.get(_uri(path, query), headers: _headers);
    if (response.statusCode != 200) {
      throw ImmichException(response.statusCode, path);
    }
    return jsonDecode(response.body);
  }

  Future<Uint8List> _bytes(String path, Map<String, String> query) async {
    final response = await _transport.get(_uri(path, query), headers: _headers);
    if (response.statusCode != 200) {
      throw ImmichException(response.statusCode, path);
    }
    return response.bodyBytes;
  }

  Uri _uri(String path, Map<String, String> query) => _base.replace(
    path: '${_base.path}$path',
    queryParameters: query.isEmpty ? null : query,
  );
}

/// An Immich request that the server refused.
class ImmichException implements Exception {
  const ImmichException(this.statusCode, this.path);

  final int statusCode;
  final String path;

  @override
  String toString() => 'Immich $path returned HTTP $statusCode';
}
