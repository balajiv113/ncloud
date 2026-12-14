import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../../core/cloud/cloud_backend.dart';
import '../../discovery_models.dart';
import '../../features/account/session_store.dart';
import '../../models.dart';
import 'librephotos_client.dart';

/// LibrePhotos uses a UUID for album membership and a separate image hash for
/// its media, metadata and bulk edit APIs. Keep the hash as nCloud's file ID.
class LibrePhotosBackend
    implements
        CloudBackend,
        CloudDescribed,
        CloudAlbumWriter,
        CloudSearch,
        ServerSignIn,
        MediaLibraryProvider {
  LibrePhotosBackend({http.Client? transport, SessionStore? store})
    : _client = LibrePhotosClient(transport: transport, store: store);
  final LibrePhotosClient _client;
  final _photos = <String, CloudFile>{};
  final _uuids = <String, String>{};
  final _areas = <String, List<CloudFile>>{};
  @override
  String get serviceName => 'LibrePhotos';
  @override
  CloudCapabilities get capabilities => const CloudCapabilities(
    photos: true,
    albums: true,
    search: true,
    deleteFiles: true,
    people: true,
    map: true,
    trash: true,
    sharing: true,
  );
  @override
  void close() => _client.close();
  @override
  Account restoreAccount(String value) => LibrePhotosAccount.decode(value);
  @override
  Future<LibrePhotosAccount> authenticate(
    Uri server,
    String loginName,
    String appPassword,
  ) => _client.login(server, loginName, appPassword);
  @override
  Future<SignInOptions> signInOptions(Uri server) =>
      _client.signInOptions(server);
  @override
  Future<Account?> signInWithSso(
    Uri server,
    SsoProvider provider,
    OpenAuthBrowser open,
    bool Function() current,
  ) => _client.signInWithSso(server, provider, open, current);
  @override
  Future<void> signOut(Account account) async {
    _photos.clear();
    _uuids.clear();
    _areas.clear();
    await _client.signOut(_user(account));
  }

  LibrePhotosAccount _user(Account a) {
    if (a is! LibrePhotosAccount) {
      throw const CloudException('Sign in to LibrePhotos.');
    }
    return a;
  }

  String _id(String? id) {
    if (id == null || !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id)) {
      throw const FormatException('Invalid LibrePhotos identifier.');
    }
    return id;
  }

  Future<List<Json>> _pages(
    LibrePhotosAccount user,
    String path, {
    Map<String, String> query = const {},
  }) async {
    final result = <Json>[];
    for (int page = 1; ; page++) {
      final reply = await _client.api(
        user,
        path,
        query: {...query, 'page': '$page', 'page_size': '500'},
      );
      if (reply is List) return reply.cast<Json>();
      final rows = (reply['results'] as List).cast<Json>();
      result.addAll(rows);
      if (reply['next'] == null) return result;
      if (rows.isEmpty || (reply['page'] != null && reply['page'] != page)) {
        throw const FormatException('Invalid LibrePhotos page.');
      }
    }
  }

  static int _epochDay(DateTime d) =>
      DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 86400000;
  static String _dayKey(int day) => day == TimelineDay.undated
      ? '1'
      : DateTime.fromMillisecondsSinceEpoch(
          day * 86400000,
          isUtc: true,
        ).toIso8601String().substring(0, 10).replaceAll('-', '');

  CloudFile _photo(
    LibrePhotosAccount user,
    Json row, {
    int? day,
    bool shared = false,
  }) {
    final hash = _id(row['image_hash'] as String?);
    final video = row['type'] == 'video' || row['video'] == true;
    final motion = row['type'] == 'motion_photo';
    final date = DateTime.tryParse(
      '${row['date'] ?? row['exif_timestamp'] ?? row['birthTime']}',
    );
    final paths = row['image_path'];
    final filename = paths is List && paths.isNotEmpty
        ? paths.first.toString().split('/').last
        : null;
    final name =
        filename ??
        '${date?.toIso8601String().substring(0, 10) ?? 'Photo'}-$hash.${video ? 'mp4' : 'jpg'}';
    final item = CloudFile(
      path: ['LibrePhotos', hash],
      name: name,
      id: hash,
      isDirectory: false,
      contentType: video ? 'video/mp4' : 'image/jpeg',
      size: (row['size'] as num?)?.toInt() ?? 0,
      taken: date,
      modified: date,
      captureDay: day,
      etag:
          '$hash:${row['thumbnail_version'] ?? row['thumbnail_revision'] ?? 0}',
      favorite: (row['rating'] as num? ?? 0) >= user.favoriteRating,
      liveId: motion ? hash : null,
      permissions: FilePermissions(
        canDelete: !shared,
        canMove: false,
        canRename: false,
      ),
    );
    if (row['id'] != null) _uuids[hash] = row['id'].toString();
    if (_photos.length >= 40000) {
      final oldest = _photos.keys.first;
      _photos.remove(oldest);
      _uuids.remove(oldest);
    }
    return _photos[hash] = item;
  }

  Future<List<TimelineDay>> _index(
    LibrePhotosAccount user,
    Map<String, String> filter,
  ) async {
    final response = await _client.api(user, 'days/', query: filter);
    return [
      for (final row in response['results'] as List)
        TimelineDay(
          row['date'] == null
              ? TimelineDay.undated
              : _epochDay(DateTime.parse(row['date'] as String)),
          row['numberOfItems'] as int,
        ),
    ];
  }

  Future<List<Json>> _day(
    LibrePhotosAccount user,
    int day,
    Map<String, String> filter,
  ) async {
    final rows = <Json>[];
    final seen = <String>{};
    String? after;
    do {
      final data = await _client.api(
        user,
        'days/${_dayKey(day)}/photos/',
        query: {...filter, 'limit': '500', 'after': ?after},
      );
      rows.addAll((data['items'] as List).cast<Json>());
      after = data['next'] as String?;
      if (after != null && !seen.add(after)) {
        throw const FormatException('Repeated LibrePhotos cursor.');
      }
    } while (after != null);
    return rows;
  }

  Future<List<CloudFile>> _area(
    LibrePhotosAccount user,
    List<PhotoMapBounds> areas,
  ) async {
    final unique = <String, CloudFile>{};
    for (final box in areas) {
      final rows = await _pages(
        user,
        'photos/in-bounds/',
        query: {
          'south': '${box.south}',
          'north': '${box.north}',
          'west': '${box.west}',
          'east': '${box.east}',
        },
      );
      for (final row in rows) {
        final date = DateTime.tryParse('${row['date']}');
        final file = _photo(
          user,
          row,
          day: date == null ? TimelineDay.undated : _epochDay(date),
        );
        unique[file.key] = file;
      }
    }
    return unique.values.toList();
  }

  @override
  Future<TimelineResult?> timeline(Account account, TimelineQuery query) async {
    final user = _user(account);
    final ids = query.dayIds;
    if (query.mapBounds case final bounds?) {
      final key = '${user.storageKey}:${bounds.map((b) => b.query).join(';')}';
      if (ids == null || !_areas.containsKey(key)) {
        final files = await _area(user, bounds);
        _areas
          ..clear()
          ..[key] = files;
      }
      final files = _areas[key]!;
      if (ids != null) {
        return TimelineResult.items(
          files.where((f) => ids.contains(f.captureDay)).toList(),
        );
      }
      final counts = <int, int>{};
      for (final f in files) {
        counts.update(f.captureDay!, (n) => n + 1, ifAbsent: () => 1);
      }
      final days = counts.keys.toList()..sort((a, b) => b.compareTo(a));
      return TimelineResult.index([
        for (final d in days) TimelineDay(d, counts[d]!),
      ]);
    }
    final filter = {
      if (query.favorites) 'favorite': 'true',
      if (query.person != null) 'person': query.person!.id,
      if (!query.favorites && query.person == null) 'archived': 'false',
    };
    if (ids == null && !query.paged) {
      return TimelineResult.index(await _index(user, filter));
    }
    final days = ids ?? (await _index(user, filter)).map((d) => d.id).toList();
    final results = <int, List<Json>>{};
    var next = 0;
    Future<void> worker() async {
      while (next < days.length) {
        final day = days[next++];
        results[day] = await _day(user, day, filter);
      }
    }

    await Future.wait([
      for (int i = 0; i < 4 && i < days.length; i++) worker(),
    ]);
    final files = [
      for (final day in days)
        for (final row in results[day]!) _photo(user, row, day: day),
    ];
    return query.paged
        ? TimelineResult.page(files, null)
        : TimelineResult.items(files);
  }

  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) async {
    final user = _user(account);
    final files = <String, CloudFile>{};
    for (final id in ids) {
      try {
        files[id] =
            _photos[id] ??
            _photo(user, await _client.api(user, 'photos/${_id(id)}/') as Json);
      } on CloudException catch (e) {
        if (e.statusCode != 404) rethrow;
      }
    }
    return files;
  }

  Future<Uint8List> _bytes(Account account, String path) async {
    final response = await _client.media(_user(account), path);
    final bytes = await response.stream.toBytes().timeout(
      const Duration(seconds: 60),
    );
    if (bytes.isEmpty) {
      throw const CloudException(
        'LibrePhotos returned empty media. Check the server media proxy configuration.',
      );
    }
    return bytes;
  }

  @override
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  }) async {
    final output = List<Uint8List?>.filled(files.length, null);
    var next = 0;
    Future<void> worker() async {
      while (next < files.length) {
        final i = next++;
        final file = files[i];
        final path = size > 500 || file.isVideo
            ? 'thumbnails_big'
            : 'square_thumbnails';
        try {
          output[i] = await _bytes(account, '$path/${_id(file.id)}');
        } on CloudException catch (e) {
          if (e.statusCode != 404) rethrow;
        }
      }
    }

    await Future.wait([
      for (int i = 0; i < 4 && i < files.length; i++) worker(),
    ]);
    return output;
  }

  @override
  Future<PlaybackSource> playbackSource(Account account, CloudFile file) async {
    final user = _user(account);
    return (
      uri: _client.url(user.server, 'media/photos/${_id(file.id)}.mp4'),
      headers: await _client.headers(user),
    );
  }

  @override
  Future<Uint8List> livePhotoVideo(Account account, CloudFile file) =>
      _bytes(account, 'embedded_media/${_id(file.id)}');
  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    final user = _user(account);
    final hash = _id(file.id);
    final detail = _photo(
      user,
      await _client.api(user, 'photos/$hash/') as Json,
    );
    if (detail.id != hash ||
        (expectedRevision != null && expectedRevision != file.etag)) {
      throw const CloudException('This photo changed. Refresh and try again.');
    }
    final response = await _client.media(user, 'photos/$hash', original: true);
    final size = response.contentLength ?? detail.size;
    if (size <= 0 ||
        (response.headers['content-type'] ?? '').contains('text/html')) {
      await response.stream.listen(null).cancel();
      throw const CloudException('LibrePhotos did not return an original.');
    }
    final original = CloudFile(
      path: file.path,
      name: detail.name,
      id: hash,
      isDirectory: false,
      contentType: response.headers['content-type'] ?? file.contentType,
      size: size,
      modified: file.modified,
      taken: file.taken,
      captureDay: file.captureDay,
      etag: file.etag,
      favorite: file.favorite,
      permissions: file.permissions,
      liveId: file.liveId,
    );
    return CloudDownload(original, response.stream);
  }

  @override
  Future<List<CloudFile>> search(
    Account account,
    CloudSearchQuery query,
  ) async {
    final user = _user(account);
    final response = await _client.api(
      user,
      'photos/searchlist/',
      query: {'search': query.text},
    );
    return [
      for (final group in response['results'] as List)
        for (final item in (group['items'] as List? ?? [group]))
          _photo(user, item as Json),
    ].take(query.limit).toList();
  }

  CloudAlbum _album(Json row, {bool shared = false}) => CloudAlbum(
    name: row['title'] as String,
    reference: ['user', row['id'].toString()],
    count: row['photo_count'] as int? ?? 0,
    coverId: row['cover_photo']?['image_hash'] as String?,
    shared: shared,
  );
  @override
  Future<List<CloudAlbum>> albums(
    Account account, {
    bool shared = false,
  }) async {
    final user = _user(account);
    final result = [
      for (final row in await _pages(
        user,
        shared ? 'albums/user/shared/tome/' : 'albums/user/list/',
      ))
        _album(row, shared: shared),
    ];
    if (shared) return result;
    for (final row in await _pages(user, 'albums/auto/list/')) {
      final photos = row['photos'];
      final cover = photos is List ? photos.firstOrNull : photos;
      final title = row['title'] as String?;
      result.add(
        CloudAlbum(
          name: title == null || title.isEmpty
              ? 'Automatic album ${row['id']}'
              : title,
          reference: ['auto', '${row['id']}'],
          count: row['photo_count'] as int? ?? 0,
          automatic: true,
          coverId: cover is Map ? cover['image_hash'] as String? : null,
        ),
      );
    }
    return result;
  }

  @override
  Future<List<CloudAlbumMember>> albumFiles(
    Account account,
    CloudAlbum album,
  ) async {
    final user = _user(account);
    final result = await _client.api(
      user,
      'albums/${album.automatic ? 'auto' : 'user'}/${_id(album.reference.last)}/',
    );
    final files = <CloudAlbumMember>[];
    final groups = album.automatic
        ? [
            {'items': result['photos']},
          ]
        : result['grouped_photos'] as List;
    for (final group in groups) {
      for (final item in group['items'] as List) {
        final f = _photo(user, item as Json, shared: album.shared);
        files.add(
          CloudAlbumMember(
            reference: [...album.reference, f.id!],
            id: f.id,
            contentType: f.contentType,
            originalName: f.name,
            size: f.size,
            modified: f.modified,
            revision: f.etag,
            favorite: f.favorite,
          ),
        );
      }
    }
    return files;
  }

  @override
  Future<CloudAlbum> createAlbum(Account account, String name) async {
    final result = await _client.api(
      _user(account),
      'albums/user/edit/',
      method: 'POST',
      body: {'title': name, 'photos': []},
    );
    return CloudAlbum(
      name: name,
      reference: ['user', result['id'].toString()],
      count: 0,
    );
  }

  @override
  Future<void> addToAlbum(
    Account account,
    CloudAlbum album,
    CloudFile file,
  ) async {
    if (album.shared || album.automatic) {
      throw const CloudException('Choose one of your own albums.');
    }
    final user = _user(account);
    final hash = _id(file.id);
    final uuid = await _uuid(user, hash);
    await _client.api(
      user,
      'albums/user/edit/${_id(album.reference.last)}/',
      method: 'PATCH',
      body: {
        'photos': [uuid],
      },
    );
  }

  Future<void> _update(
    Account account,
    String id,
    String field,
    bool value,
  ) async {
    final response = await _client.api(
      _user(account),
      'photosedit/${field == 'deleted' ? 'setdeleted' : 'favorite'}/',
      method: 'POST',
      body: {
        'image_hashes': [_id(id)],
        field: value,
      },
    );
    if (response['status'] != true ||
        (response['count'] == 0 &&
            !(response['not_updated_hashes'] as List? ?? const []).contains(
              id,
            ))) {
      throw const CloudException('LibrePhotos could not update this photo.');
    }
    _photos.remove(id);
  }

  @override
  Future<void> setFavorite(Account account, CloudFile file, bool value) =>
      _update(account, _id(file.id), 'favorite', value);
  @override
  Future<void> delete(Account account, CloudFile file) =>
      _update(account, _id(file.id), 'deleted', true);
  @override
  Future<void> restore(Account account, TrashEntry entry) =>
      _update(account, entry.key, 'deleted', false);
  @override
  Future<List<TrashEntry>> trash(Account account) async {
    final user = _user(account);
    const filter = {'in_trashcan': 'true'};
    final result = <TrashEntry>[];
    for (final day in await _index(user, filter)) {
      for (final row in await _day(user, day.id, filter)) {
        final f = _photo(user, row, day: day.id);
        result.add(
          TrashEntry(
            key: f.id!,
            name: f.name,
            originalPath: 'LibrePhotos',
            deleted: DateTime.tryParse('${row['trashed_at']}'),
          ),
        );
      }
    }
    return result;
  }

  @override
  Future<List<RecognizedPerson>?> people(
    Account account, {
    List<String> path = const [],
    bool optional = false,
  }) async => [
    for (final p in await _pages(_user(account), 'persons/'))
      RecognizedPerson(
        id: '${p['id']}',
        name: p['name'] as String? ?? '',
        count: p['face_count'] as int? ?? 0,
        cover: Uri.tryParse('${p['face_url'] ?? ''}')?.pathSegments.lastOrNull,
      ),
  ];
  @override
  Future<Uint8List> personPreview(Account account, RecognizedPerson person) {
    final name = person.cover;
    if (name == null ||
        !RegExp(r'^[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9]+)?$').hasMatch(name)) {
      throw const CloudException('No face preview is available.');
    }
    return _bytes(account, 'faces/$name');
  }

  Future<List<PhotoMapCluster>> _points(Account account) async {
    final result = await _client.api(_user(account), 'photos/map-points/');
    return [
      for (final p in result['points'] as List)
        PhotoMapCluster(
          id: '${p[0]}:${p[1]}',
          location: PhotoLocation(
            (p[0] as num).toDouble(),
            (p[1] as num).toDouble(),
          ),
          count: (p[2] as num).toInt(),
        ),
    ];
  }

  @override
  Future<PhotoLocation?> mapPosition(Account account) async =>
      (await _points(account)).firstOrNull?.location;
  @override
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  }) async => (await _points(account))
      .where(
        (p) =>
            p.location.latitude >= bounds.south &&
            p.location.latitude <= bounds.north &&
            p.location.longitude >= bounds.west &&
            p.location.longitude <= bounds.east,
      )
      .toList();

  @override
  Future<({String id, bool duplicate})> importMedia(
    Account account,
    String filename,
    int size,
    Stream<List<int>> Function() open, {
    required void Function(int) progress,
    required void Function() check,
  }) async {
    validateName(filename);
    if (size <= 0) throw const FormatException('Empty media file.');
    final user = _user(account);
    final digest = (await md5.bind(open()).first).toString();
    final hash = '$digest${user.userId}';
    check();
    final known = await _client.api(user, 'exists/$hash/');
    if (known['exists'] == true) return (id: hash, duplicate: true);
    const chunkSize = 4 * 1024 * 1024;
    final buffer = BytesBuilder(copy: false);
    String? upload;
    int offset = 0;
    Future<void> send() async {
      check();
      final chunk = buffer.takeBytes();
      final response = await _client.form(
        user,
        'upload/',
        {
          'offset': '$offset',
          'md5': digest,
          if (upload != null) 'upload_id': upload!,
        },
        chunk: chunk,
        name: filename,
        offset: offset,
        size: size,
      );
      final next = response['upload_id'] as String;
      if ((upload != null && next != upload) ||
          response['offset'] != offset + chunk.length) {
        throw const CloudException(
          'LibrePhotos did not confirm the upload offset.',
        );
      }
      upload = next;
      offset += chunk.length;
      progress(offset);
    }

    await for (final chunk in open()) {
      for (int i = 0; i < chunk.length;) {
        final end = (i + chunkSize - buffer.length).clamp(0, chunk.length);
        buffer.add(chunk.sublist(i, end));
        i = end;
        if (buffer.length == chunkSize) await send();
      }
    }
    if (buffer.isNotEmpty) await send();
    if (offset != size || upload == null) {
      throw const CloudException('The media changed during upload.');
    }
    check();
    final result = await _client.form(user, 'upload/complete/', {
      'upload_id': upload!,
      'md5': digest,
      'filename': filename,
    });
    if (result['photo_id'] == null && result['job_id'] == null) {
      throw const CloudException(
        'LibrePhotos did not acknowledge this import.',
      );
    }
    return (id: hash, duplicate: result['detail'] != null);
  }

  @override
  Stream<Set<String>?> changes(Account account) => const Stream.empty();
  @override
  Future<List<List<String>>> incomingSharedFolders(Account account) async =>
      const [];
  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    if (path.isEmpty && metadataOnly) return const FolderListing();
    return _unsupported();
  }

  Never _unsupported() => throw const CloudException(
    'This action requires a file storage provider.',
  );
  @override
  Future<LoginFlow> startLogin(Uri server) async => _unsupported();
  @override
  Future<Account?> pollLogin(Uri server, LoginFlow flow) async =>
      _unsupported();
  @override
  Future<({List<CloudFile> covers, List<PhotoFolder> children})> photoFolder(
    Account account,
    PhotoFolder folder, {
    bool includeChildrenWithMedia = false,
  }) async => _unsupported();
  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async => _unsupported();
  @override
  Future<void> copy(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async => _unsupported();
  @override
  Future<void> createFolder(Account account, List<String> path) async =>
      _unsupported();
  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) async => _unsupported();
  @override
  Future<RemoteStat?> stat(Account account, List<String> path) async =>
      _unsupported();
  @override
  Future<void> ensureFolder(Account account, List<String> path) async =>
      _unsupported();
  Future<String> _uuid(LibrePhotosAccount user, String hash) async {
    final id =
        _uuids[hash] ??
        (await _client.api(user, 'photos/$hash/'))['id'] as String?;
    return _id(id);
  }

  FileShare _link(LibrePhotosAccount user, String id, Json data) {
    final url = user.server.resolve(data['url'] as String);
    if (url.origin != user.server.origin || url.userInfo.isNotEmpty) {
      throw const CloudException(
        'LibrePhotos returned a link outside this server.',
      );
    }
    return FileShare(
      id: id,
      kind: ShareKind.link,
      url: url,
      expiration: data['expires_at'] as String?,
    );
  }

  @override
  Future<List<FileShare>> shares(Account account, CloudFile file) async {
    final user = _user(account);
    final result = await _client.api(user, 'photo/share/list/');
    return [
      for (final link in result['results'] as List)
        if (link['image_hash'] == file.id && link['enabled'] == true)
          _link(user, link['photo_id'] as String, link as Json),
    ];
  }

  @override
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  }) async {
    if (password?.isNotEmpty == true) {
      throw const CloudException('LibrePhotos links do not support passwords.');
    }
    final user = _user(account);
    final uuid = await _uuid(user, _id(file.id));
    final result = await _client.api(
      user,
      'photo/share/',
      method: 'POST',
      body: {
        'photo_id': uuid,
        'action': 'enable',
        if (expires != null) 'expires_at': expires.toUtc().toIso8601String(),
      },
    );
    return _link(user, uuid, result['share'] as Json);
  }

  @override
  Future<List<Sharee>> findSharees(
    Account account,
    String query, {
    required bool folder,
  }) async => _unsupported();
  @override
  Future<FileShare> shareWith(
    Account account,
    CloudFile file,
    Sharee sharee, {
    bool canEdit = false,
  }) async => _unsupported();
  @override
  Future<FileShare> setShareEditable(
    Account account,
    FileShare share,
    bool canEdit,
  ) async => _unsupported();
  @override
  Future<void> revokeShare(Account account, FileShare share) async {
    final result = await _client.api(
      _user(account),
      'photo/share/',
      method: 'POST',
      body: {'photo_id': _id(share.id), 'action': 'disable'},
    );
    if (result['share']?['enabled'] != false) {
      throw const CloudException('Could not revoke the LibrePhotos link.');
    }
  }
}
