import 'dart:async';
import 'dart:math' as math;
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import '../../models.dart';
import '../../discovery_models.dart';
import '../../core/cloud/cloud_backend.dart';
import 'nextcloud_account.dart';
import 'nextcloud_change_feed.dart';
import 'nextcloud_discovery.dart';

Uri serverEndpoint(
  Uri server,
  List<String> segments, [
  Map<String, String>? query,
]) => server.replace(
  pathSegments: [
    ...server.pathSegments.where((s) => s.isNotEmpty),
    ...segments,
  ],
  queryParameters: query,
);

class _NextcloudLoginFlow implements LoginFlow {
  _NextcloudLoginFlow(
    this.login,
    this.poll,
    this.token,
    this.server,
    this.owner,
  );

  @override
  final Uri login;
  final Uri poll;
  final String token;
  final Uri server;
  final NextcloudClient owner;
  NextcloudAccount? exchanged;
  NextcloudAccount? verified;
  Future<NextcloudAccount?>? polling;
}

extension NextcloudAuthorization on Account {
  String get authorization =>
      'Basic ${base64Encode(utf8.encode('$loginName:$appPassword'))}';
}

class NextcloudClient
    implements
        CloudBackend,
        CloudStorageInfo,
        CloudAlbumWriter,
        CloudDescribed,
        CloudSearch,
        CloudChecksums,
        ResumableUploads {
  @override
  CloudCapabilities get capabilities => CloudCapabilities.all;

  NextcloudClient({
    http.Client? transport,
    Future<WebSocket> Function(Uri)? connectPush,
    this.chunkBytes = 32 * 1024 * 1024,
    this.minPieceBytes = 512 * 1024,
    this.joinCheckEvery = const Duration(seconds: 15),
    this.joinChecks = 40,
  }) : _transport = transport ?? http.Client(),
       _connectPush = connectPush;

  final http.Client _transport;

  /// The size of each piece of a large upload. It stays under the request size
  /// limits that proxies and CDNs commonly set (often 100 MB).
  final int chunkBytes;

  /// The smallest piece a chunked upload falls back to when the server refuses
  /// pieces as too large.
  final int minPieceBytes;

  /// After the pieces are sent, the server joins them, which for a large file
  /// can take longer than a proxy waits. If the answer is lost, the new file is
  /// looked for this often, this many times, before the upload counts as failed.
  final Duration joinCheckEvery;
  final int joinChecks;

  @override
  NextcloudAccount restoreAccount(String value) {
    final data = (jsonDecode(value) as Map).cast<String, dynamic>();
    if (data['provider'] != null && data['provider'] != 'nextcloud') {
      throw const FormatException('Unsupported cloud account provider.');
    }
    return NextcloudAccount.decode(data);
  }

  final Future<WebSocket> Function(Uri)? _connectPush;
  final _pushEndpoints = <Account, Future<Uri?>>{};
  final _previewQueue = Queue<Completer<void>>();
  int _activePreviews = 0;
  static const _timeout = Duration(seconds: 45);
  static const photoLimit = 200;
  // Nextcloud's DAV FileSearchBackend rejects more than 100 comparisons.
  static const fileIdLimit = 100;
  static const _fileIdConcurrency = 4;
  static const _properties = '''
    <d:displayname/><d:resourcetype/><d:getcontenttype/>
    <d:getcontentlength/><d:getlastmodified/><d:getetag/><oc:fileid/><oc:favorite/>
    <oc:permissions/><oc:share-types/><nc:is-mount-root/>
    <nc:metadata-photos-original_date_time/>
  ''';

  @override
  void close() => _transport.close();

  Future<http.Response> _request(
    String method,
    Uri uri, {
    Account? account,
    String? body,
    Map<String, String> headers = const {},
  }) async {
    final request = http.Request(method, uri)
      ..followRedirects = false
      ..headers.addAll({
        'User-Agent': 'ncloud/0.5.5',
        if (account != null) 'Authorization': account.authorization,
        ...headers,
      });
    if (body != null) request.body = body;
    try {
      return await http.Response.fromStream(
        await _transport.send(request).timeout(_timeout),
      ).timeout(_timeout);
    } on TimeoutException {
      throw const CloudException(
        'The server timed out. Please try again.',
        retryable: true,
      );
    } on http.ClientException {
      throw const CloudException(
        'Cannot reach the server. Check your connection and HTTPS certificate.',
        retryable: true,
      );
    } on SocketException {
      throw const CloudException(
        'Cannot reach the server. Check your connection.',
        retryable: true,
      );
    }
  }

  void _expect(http.Response response, Set<int> statuses) {
    if (statuses.contains(response.statusCode)) return;
    throw statusError(response.statusCode);
  }

  static CloudException statusError(int status) => CloudException(
    switch (status) {
      301 ||
      302 ||
      307 ||
      308 => 'The server redirected this request. Use its final HTTPS address.',
      401 =>
        'Sign-in expired or credentials are incorrect. Reconnect in Settings.',
      403 => 'Your account does not have permission for this action.',
      404 => 'This item or API is not available on the server.',
      405 || 501 => 'This server does not support this operation.',
      409 => 'The parent folder no longer exists. Refresh and try again.',
      412 => 'An item with that name already exists. Choose a different name.',
      413 => 'The server rejected the file size. Check its upload limits.',
      423 => 'This file is locked. Please try again later.',
      429 => 'Too many requests. Wait a moment and try again.',
      507 => 'Your server storage is full.',
      _ => 'The server returned HTTP $status. Please try again.',
    },
    statusCode: status,
    retryable:
        status == 408 || status == 429 || (status >= 500 && status < 600),
  );

  Uri _trustedUri(Uri server, String value) {
    final uri = normalizeServer(value);
    if (uri.origin != server.origin) {
      throw const CloudException(
        'The login response points to another server. Use the final server URL.',
      );
    }
    return uri;
  }

  @override
  Future<LoginFlow> startLogin(Uri server) async {
    final response = await _request(
      'POST',
      serverEndpoint(server, ['index.php', 'login', 'v2']),
    );
    _expect(response, {200});
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    final poll = data['poll'] as Map<String, dynamic>;
    return _NextcloudLoginFlow(
      _trustedUri(server, data['login'] as String),
      _trustedUri(server, poll['endpoint'] as String),
      poll['token'] as String,
      server,
      this,
    );
  }

  @override
  Future<NextcloudAccount?> pollLogin(Uri server, LoginFlow flow) async {
    if (flow is! _NextcloudLoginFlow ||
        !identical(flow.owner, this) ||
        flow.server != server) {
      throw const CloudException(
        'The login flow is not valid for this server.',
      );
    }
    if (flow.verified case final account?) return account;
    return flow.polling ??= _pollLogin(
      server,
      flow,
    ).whenComplete(() => flow.polling = null);
  }

  Future<NextcloudAccount?> _pollLogin(
    Uri server,
    _NextcloudLoginFlow flow,
  ) async {
    if (flow.exchanged == null) {
      final response = await _request(
        'POST',
        flow.poll,
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: Uri(queryParameters: {'token': flow.token}).query,
      );
      if (response.statusCode == 404) return null;
      _expect(response, {200});
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      flow.exchanged = NextcloudAccount(
        server: _trustedUri(server, data['server'] as String),
        loginName: data['loginName'] as String,
        appPassword: data['appPassword'] as String,
        userId: '',
        displayName: '',
      );
    }
    final credentials = flow.exchanged!;
    try {
      return flow.verified = await authenticate(
        credentials.server,
        credentials.loginName,
        credentials.appPassword,
      );
    } on CloudException catch (error) {
      if (error.statusCode == 401) {
        throw CloudException(
          error.message,
          statusCode: error.statusCode,
          retryable: true,
        );
      }
      rethrow;
    }
  }

  @override
  Future<NextcloudAccount> authenticate(
    Uri server,
    String loginName,
    String appPassword,
  ) async {
    if (loginName.trim().isEmpty ||
        appPassword.isEmpty ||
        loginName.contains(':')) {
      throw const CloudException('Enter your username and an app password.');
    }
    final pending = NextcloudAccount(
      server: server,
      loginName: loginName.trim(),
      appPassword: appPassword,
      userId: '',
      displayName: '',
    );
    final data = await _profile(pending);
    final id = data['id'] as String;
    if (id.isEmpty) {
      throw const CloudException('The server returned an empty user ID.');
    }
    return NextcloudAccount(
      server: server,
      loginName: pending.loginName,
      appPassword: appPassword,
      userId: id,
      displayName:
          (data['display-name'] ?? data['displayname'] ?? id) as String,
    );
  }

  @override
  Future<StorageUsage> storageUsage(Account account) async {
    final data = await _profile(account);
    final quota = data['quota'];
    if (quota is! Map) return (used: null, total: null);
    final used = int.tryParse('${quota['used']}');
    final total = int.tryParse('${quota['total']}');
    return (
      used: used != null && used >= 0 ? used : null,
      total: total != null && total > 0 && quota['quota'] != -3 ? total : null,
    );
  }

  Future<Map<String, dynamic>> _profile(Account account) async {
    final response = await _request(
      'GET',
      serverEndpoint(
        account.server,
        ['ocs', 'v2.php', 'cloud', 'user'],
        {'format': 'json'},
      ),
      account: account,
      headers: {'OCS-APIRequest': 'true', 'Accept': 'application/json'},
    );
    _expect(response, {200});
    final ocs =
        (jsonDecode(response.body) as Map<String, dynamic>)['ocs']
            as Map<String, dynamic>;
    final meta = ocs['meta'] as Map<String, dynamic>;
    if (meta['status'] != 'ok') {
      final code = int.tryParse('${meta['statuscode']}');
      if (code == 997 || code == 401) throw statusError(401);
      if (code == 403) throw statusError(403);
      throw const CloudException('Nextcloud could not verify this account.');
    }
    return ocs['data'] as Map<String, dynamic>;
  }

  Uri davUri(Account account, List<String> path) => serverEndpoint(
    account.server,
    ['remote.php', 'dav', 'files', account.userId, ...path],
  );

  Uri fileUri(Account account, CloudFile file) => file.albumReference == null
      ? davUri(account, file.path)
      : serverEndpoint(account.server, [
          'remote.php',
          'dav',
          ...file.albumReference!,
        ]);

  @override
  Future<PlaybackSource> playbackSource(Account account, CloudFile file) async {
    file = await _fileForAction(account, file);
    return (
      uri: fileUri(account, file),
      headers: {'Authorization': account.authorization},
    );
  }

  static const _maxLiveVideoBytes = 64 * 1024 * 1024;
  static const _maxRedirects = 3;

  @override
  Future<Uint8List> livePhotoVideo(Account account, CloudFile file) async {
    final id = file.id;
    final liveId = file.liveId;
    if (id == null || liveId == null) {
      throw const CloudException('This photo has no live video.');
    }
    var uri = serverEndpoint(
      account.server,
      ['index.php', 'apps', 'memories', 'api', 'video', 'livephoto', id],
      {'liveid': liveId},
    );
    // An iPhone's separate video file is reached through a redirect; the
    // credentials never leave the account's own server.
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'User-Agent': 'ncloud/0.5.5',
          'Authorization': account.authorization,
        });
      final response = await _transport.send(request).timeout(_timeout);
      final status = response.statusCode;
      if (const {301, 302, 303, 307, 308}.contains(status)) {
        await response.stream.drain<void>().timeout(_timeout);
        final next = response.headers['location'];
        if (next == null) throw statusError(status);
        uri = uri.resolve(next);
        if (uri.origin != account.server.origin) {
          throw const CloudException(
            'The server sent the live video somewhere else. Open the original instead.',
          );
        }
        continue;
      }
      if (status != 200) {
        await response.stream.drain<void>().timeout(_timeout);
        throw status == 404
            ? const CloudException(
                'The live video is not available on the server.',
              )
            : statusError(status);
      }
      if ((response.contentLength ?? 0) > _maxLiveVideoBytes) {
        await response.stream.drain<void>().timeout(_timeout);
        throw const CloudException('The live video is too large to play here.');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(_timeout)) {
        bytes.add(chunk);
        if (bytes.length > _maxLiveVideoBytes) {
          throw const CloudException(
            'The live video is too large to play here.',
          );
        }
      }
      return bytes.takeBytes();
    }
    throw const CloudException(
      'The server redirected the live video too often.',
    );
  }

  Future<CloudFile> _fileForAction(Account account, CloudFile file) async {
    if (!file.pending) return file;
    final id = file.id;
    if (id == null) {
      throw const CloudException('This item has no location reference.');
    }
    final found =
        (await resolveFileIds(account, [id]))[id] ??
        (throw const CloudException('This item is no longer available.'));
    final day = file.captureDay;
    return day == null
        ? found
        : found.withCaptureDate(
            file.taken ?? found.modified ?? DateTime.now(),
            file.etag ?? found.etag,
            day: day,
          );
  }

  @override
  Stream<Set<String>?> changes(Account account) =>
      nextcloudChanges(account, () async {
        try {
          return await _pushEndpoints.putIfAbsent(
            account,
            () => pushEndpoint(account),
          );
        } catch (_) {
          _pushEndpoints.remove(account);
          rethrow;
        }
      }, connect: _connectPush);

  @override
  Future<CloudAlbum> createAlbum(Account account, String name) async {
    validateName(name);
    final reference = ['photos', account.userId, 'albums', name];
    final response = await _request(
      'MKCOL',
      serverEndpoint(account.server, ['remote.php', 'dav', ...reference]),
      account: account,
    );
    if (response.statusCode == 405) {
      throw const CloudException(
        'This album already exists or Photos is unavailable.',
      );
    }
    _expect(response, {201});
    return CloudAlbum(name: name, reference: reference, count: 0);
  }

  @override
  Future<void> addToAlbum(
    Account account,
    CloudAlbum album,
    CloudFile file,
  ) async {
    if (album.shared ||
        album.reference.length != 4 ||
        !pathStartsWith(album.reference, [
          'photos',
          account.userId,
          'albums',
        ]) ||
        !file.isMedia ||
        file.readOnly) {
      throw const CloudException(
        'Choose your own album and a Nextcloud photo or video.',
      );
    }
    final source = await _fileForAction(account, file);
    validateName(album.reference.last);
    validateName(source.name);
    final target = serverEndpoint(account.server, [
      'remote.php',
      'dav',
      ...album.reference,
      source.name,
    ]);
    final response = await _request(
      'COPY',
      davUri(account, source.path),
      account: account,
      headers: {'Destination': target.toString(), 'Overwrite': 'F'},
    );
    _expect(response, {201, 204});
  }

  @override
  Future<List<CloudAlbum>> albums(
    Account account, {
    bool shared = false,
  }) async {
    final path = ['photos', account.userId, shared ? 'sharedalbums' : 'albums'];
    final response = await _request(
      'PROPFIND',
      serverEndpoint(account.server, ['remote.php', 'dav', ...path]),
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body: '''<d:propfind xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
        <d:prop><d:displayname/><nc:original-name/><nc:nbItems/><nc:last-photo/></d:prop>
      </d:propfind>''',
    );
    if (response.statusCode == 404 || response.statusCode == 405) return [];
    _expect(response, {207});
    final root = serverEndpoint(account.server, [
      'remote.php',
      'dav',
      ...path,
    ]).pathSegments;
    final result = <CloudAlbum>[];
    for (final entry in XmlDocument.parse(
      response.body,
    ).findAllElements('response', namespaceUri: 'DAV:')) {
      final href = entry.getElement('href', namespaceUri: 'DAV:')?.innerText;
      if (href == null) continue;
      final uri = Uri.parse(href);
      if (uri.hasAuthority && uri.origin != account.server.origin) continue;
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.length != root.length + 1 ||
          !pathStartsWith(segments, root) ||
          segments.any((s) => s == '.' || s == '..' || s.contains('/'))) {
        continue;
      }
      final props = _successfulProps(entry);
      if (props.isEmpty) continue;
      String value(String name, String ns) =>
          props
              .map((p) => p.getElement(name, namespaceUri: ns)?.innerText)
              .nonNulls
              .firstOrNull ??
          '';
      final name = value('original-name', 'http://nextcloud.org/ns');
      final display = value('displayname', 'DAV:');
      final cover = value('last-photo', 'http://nextcloud.org/ns');
      result.add(
        CloudAlbum(
          name: name.isNotEmpty
              ? name
              : display.isNotEmpty
              ? display
              : segments.last,
          reference: [...path, segments.last],
          count: int.tryParse(value('nbItems', 'http://nextcloud.org/ns')) ?? 0,
          coverId: cover.isEmpty || cover == '0' ? null : cover,
          shared: shared,
        ),
      );
    }
    return result;
  }

  static List<XmlElement> _successfulProps(XmlElement entry) => entry
      .findElements('propstat', namespaceUri: 'DAV:')
      .where(
        (p) => RegExp(r'\s200(?:\s|$)').hasMatch(
          p.getElement('status', namespaceUri: 'DAV:')?.innerText ?? '',
        ),
      )
      .map((p) => p.getElement('prop', namespaceUri: 'DAV:'))
      .nonNulls
      .toList();

  @override
  Future<List<CloudAlbumMember>> albumFiles(
    Account account,
    CloudAlbum album,
  ) async {
    final response = await _request(
      'PROPFIND',
      serverEndpoint(account.server, ['remote.php', 'dav', ...album.reference]),
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '''<d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"
        xmlns:nc="http://nextcloud.org/ns"><d:prop>$_properties
        <nc:file-name/><nc:photos-collection-file-original-filename/></d:prop></d:propfind>''',
    );
    _expect(response, {207});
    final root = serverEndpoint(account.server, [
      'remote.php',
      'dav',
      ...album.reference,
    ]).pathSegments;
    final result = <CloudAlbumMember>[];
    for (final entry in XmlDocument.parse(
      response.body,
    ).findAllElements('response', namespaceUri: 'DAV:')) {
      final href = entry.getElement('href', namespaceUri: 'DAV:')?.innerText;
      if (href == null) continue;
      final uri = Uri.parse(href);
      if (uri.hasAuthority && uri.origin != account.server.origin) continue;
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.length != root.length + 1 ||
          !pathStartsWith(segments, root) ||
          segments.any((s) => s == '.' || s == '..' || s.contains('/'))) {
        continue;
      }
      final props = _successfulProps(entry);
      if (props.isEmpty) continue;
      String value(String name, [String ns = 'DAV:']) =>
          props
              .map((p) => p.getElement(name, namespaceUri: ns)?.innerText)
              .nonNulls
              .firstOrNull ??
          '';
      final id = value('fileid', 'http://owncloud.org/ns');
      final name = value('file-name', 'http://nextcloud.org/ns');
      final display = value('displayname');
      final type = value('getcontenttype');
      final revision = value('getetag');
      final favorite = value('favorite', 'http://owncloud.org/ns');
      result.add(
        CloudAlbumMember(
          reference: [...album.reference, segments.last],
          id: id.isEmpty ? null : id,
          originalName: name.isEmpty ? null : name,
          displayName: display.isEmpty ? null : display,
          contentType: type.isEmpty ? null : type,
          size: int.tryParse(value('getcontentlength')),
          modified: _parseModified(value('getlastmodified')),
          revision: revision.isEmpty ? null : revision,
          favorite: favorite.isEmpty ? null : favorite == '1',
        ),
      );
    }
    return result;
  }

  Future<String?> _folderEtag(
    Account account,
    List<String> path, {
    bool optional = false,
  }) async {
    final response = await _request(
      'PROPFIND',
      davUri(account, path),
      account: account,
      headers: {'Depth': '0', 'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/>'
          '</d:prop></d:propfind>',
    );
    if (optional && {404, 405, 501}.contains(response.statusCode)) return null;
    _expect(response, {207});
    final root = XmlDocument.parse(response.body);
    for (final propstat in root.findAllElements(
      'propstat',
      namespaceUri: 'DAV:',
    )) {
      if (!RegExp(r'\s200(?:\s|$)').hasMatch(
        propstat.getElement('status', namespaceUri: 'DAV:')?.innerText ?? '',
      )) {
        continue;
      }
      final etag = propstat
          .getElement('prop', namespaceUri: 'DAV:')
          ?.getElement('getetag', namespaceUri: 'DAV:')
          ?.innerText
          .trim();
      if (etag != null && etag.isNotEmpty) return etag;
    }
    return null;
  }

  /// Never send account credentials to another origin advertised by a server.
  Future<Uri?> pushEndpoint(Account account) async {
    final response = await _request(
      'GET',
      serverEndpoint(
        account.server,
        ['ocs', 'v2.php', 'cloud', 'capabilities'],
        {'format': 'json'},
      ),
      account: account,
      headers: {'OCS-APIRequest': 'true', 'Accept': 'application/json'},
    );
    if ({404, 405, 501}.contains(response.statusCode)) return null;
    _expect(response, {200});
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final ocs = body['ocs'] as Map<String, dynamic>;
    final meta = ocs['meta'] as Map<String, dynamic>?;
    if (meta != null &&
        meta['statuscode'] != 100 &&
        meta['statuscode'] != 200) {
      throw const CloudException('Could not discover Nextcloud push support.');
    }
    final data = ocs['data'] as Map<String, dynamic>;
    final capabilities = data['capabilities'] as Map<String, dynamic>;
    final push = capabilities['notify_push'] as Map<String, dynamic>?;
    final endpoints = push?['endpoints'] as Map<String, dynamic>?;
    final value = endpoints?['websocket'];
    if (value == null) return null;
    if (value is! String) {
      throw const CloudException('The push endpoint is invalid.');
    }
    final uri = Uri.parse(value);
    final https = uri.replace(scheme: 'https');
    if (uri.scheme != 'wss' ||
        uri.userInfo.isNotEmpty ||
        uri.fragment.isNotEmpty ||
        https.origin != account.server.origin) {
      throw const CloudException(
        'Push requires a secure endpoint on the same server. Using change checks instead.',
      );
    }
    return uri;
  }

  /// Lists direct children plus the folder's own entry, whose recursive etag
  /// lets cached listings be reused while nothing below it changed.
  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    if (metadataOnly) {
      return FolderListing(
        revision: await _folderEtag(account, path, optional: optional),
      );
    }
    final response = await _request(
      'PROPFIND',
      davUri(account, path),
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '''
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"
          xmlns:nc="http://nextcloud.org/ns">
          <d:prop>$_properties</d:prop>
        </d:propfind>
      ''',
    );
    _expect(response, {207});
    final entries = parseFiles(response.body, account);
    final children = <String, CloudFile>{};
    for (final file in entries) {
      if (file.path.length == path.length + 1 &&
          pathStartsWith(file.path, path)) {
        children.putIfAbsent(file.key, () => file);
      }
    }
    final self = entries
        .where(
          (f) => f.path.length == path.length && pathStartsWith(f.path, path),
        )
        .firstOrNull;
    return FolderListing(
      self: self,
      revision: self?.etag,
      children: children.values.toList()
        ..sort((a, b) {
          if (a.isDirectory != b.isDirectory) {
            return a.isDirectory ? -1 : 1;
          }
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        }),
    );
  }

  Future<TimelineResult> _mediaPage(
    Account account, {
    bool favorites = false,
    List<String> path = const [],
    String? cursor,
    int limit = photoLimit,
    bool recursive = true,
  }) async {
    final offset = cursor == null ? 0 : int.tryParse(cursor);
    if (offset == null || offset < 0 || limit <= 0) {
      throw const FormatException('Invalid media page request.');
    }
    final page = await searchPage(
      account,
      favorites: favorites,
      path: path,
      offset: offset,
      limit: limit,
      recursive: recursive,
    );
    return TimelineResult.page(
      page.files,
      page.scanned == limit ? '${offset + page.scanned}' : null,
    );
  }

  /// Reports server results before filtering so paging advances correctly.
  /// Searches the whole library for photos and videos whose names contain
  /// [query.text] and that were modified in the given range.
  @override
  Future<List<CloudFile>> search(
    Account account,
    CloudSearchQuery query,
  ) async {
    final text = query.text.trim().replaceAll(RegExp(r'[%_\\]'), '');
    if (text.isEmpty) return [];
    final clauses = [
      '<d:or><d:like><d:prop><d:displayname/></d:prop><d:literal>%$text%</d:literal></d:like></d:or>',
      '<d:or><d:like><d:prop><d:getcontenttype/></d:prop><d:literal>image/%</d:literal></d:like><d:like><d:prop><d:getcontenttype/></d:prop><d:literal>video/%</d:literal></d:like></d:or>',
      if (query.from != null)
        '<d:gte><d:prop><d:getlastmodified/></d:prop><d:literal>${query.from!.toUtc().toIso8601String()}</d:literal></d:gte>',
      if (query.to != null)
        '<d:lt><d:prop><d:getlastmodified/></d:prop><d:literal>${query.to!.toUtc().toIso8601String()}</d:literal></d:lt>',
    ];
    final scope = XmlText(
      ['', 'files', account.userId].join('/'),
    ).toXmlString();
    final response = await _request(
      'SEARCH',
      serverEndpoint(account.server, ['remote.php', 'dav', '']),
      account: account,
      headers: {'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '''
        <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
          <d:basicsearch>
            <d:select><d:prop>$_properties</d:prop></d:select>
            <d:from><d:scope><d:href>$scope</d:href><d:depth>infinity</d:depth></d:scope></d:from>
            <d:where><d:and>${clauses.join()}</d:and></d:where>
            <d:orderby><d:order><d:prop><d:getlastmodified/></d:prop><d:descending/></d:order></d:orderby>
            <d:limit><d:nresults>${query.limit}</d:nresults></d:limit>
          </d:basicsearch>
        </d:searchrequest>
      ''',
    );
    _expect(response, {207});
    return parseFiles(response.body, account).where((f) => f.isMedia).toList();
  }

  Future<({List<CloudFile> files, int scanned})> searchPage(
    Account account, {
    bool favorites = false,
    List<String> path = const [],
    int offset = 0,
    int limit = photoLimit,
    List<String>? fileIds,
    bool recursive = true,
  }) async {
    // Relative SEARCH scopes are literal DAV paths, not URI-encoded URLs.
    final scope = XmlText(
      ['', 'files', account.userId, ...path].join('/'),
    ).toXmlString();
    final where = fileIds != null
        ? '<d:or>${fileIds.map((id) => '<d:eq><d:prop><oc:fileid/></d:prop><d:literal>${XmlText(id).toXmlString()}</d:literal></d:eq>').join()}</d:or>'
        : favorites
        ? '<d:eq><d:prop><oc:favorite/></d:prop><d:literal>1</d:literal></d:eq>'
        : '''<d:or>
            <d:like><d:prop><d:getcontenttype/></d:prop><d:literal>image/%</d:literal></d:like>
            <d:like><d:prop><d:getcontenttype/></d:prop><d:literal>video/%</d:literal></d:like>
          </d:or>''';
    final response = await _request(
      'SEARCH',
      serverEndpoint(account.server, ['remote.php', 'dav', '']),
      account: account,
      headers: {'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '''
        <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns" xmlns:sd="https://github.com/icewind1991/SearchDAV/ns">
          <d:basicsearch>
            <d:select><d:prop>$_properties</d:prop></d:select>
            <d:from><d:scope><d:href>$scope</d:href><d:depth>${recursive ? 'infinity' : '1'}</d:depth></d:scope></d:from>
            <d:where>$where</d:where>
            <d:orderby><d:order><d:prop><d:getlastmodified/></d:prop><d:descending/></d:order></d:orderby>
            <d:limit><d:nresults>$limit</d:nresults><sd:firstresult>$offset</sd:firstresult></d:limit>
          </d:basicsearch>
        </d:searchrequest>
      ''',
    );
    _expect(response, {207});
    final files = parseFiles(response.body, account);
    return (
      files: files
          .where((f) => favorites ? f.favorite : f.isMedia)
          // Nextcloud ignores SEARCH depth 1 and returns nested files too.
          .where((f) => recursive || f.path.length == path.length + 1)
          .toList(),
      scanned: files.length,
    );
  }

  Future<List<dynamic>?> _memories(
    Account account,
    List<String> endpoint,
    Map<String, String> query, {
    bool optional = false,
    String? disabledMessage,
  }) async {
    final response = await _request(
      'GET',
      serverEndpoint(account.server, [
        'index.php',
        'apps',
        'memories',
        'api',
        ...endpoint,
      ], query),
      account: account,
      headers: {'Accept': 'application/json', 'OCS-APIRequest': 'true'},
    );
    if (optional &&
        (response.statusCode == 404 || response.statusCode == 405)) {
      return null;
    }
    if (response.statusCode == 412 && disabledMessage != null) {
      throw CloudException(disabledMessage);
    }
    _expect(response, {200});
    final json = jsonDecode(response.body);
    if (json is! List) {
      throw const FormatException('Unsupported Memories API response.');
    }
    return json;
  }

  @override
  Future<List<RecognizedPerson>?> people(
    Account account, {
    List<String> path = const [],
    bool optional = false,
  }) async {
    final rows = await _memories(
      account,
      ['clusters', 'recognize'],
      {'folder': '/${path.join('/')}', 'recursive': '1'},
      optional: optional,
      disabledMessage:
          'Recognize face recognition is not enabled or needs an update on this server.',
    );
    if (rows == null) return null;
    final people = [
      for (final row in rows)
        if (row is Map<String, dynamic>)
          parseNextcloudPerson(row)
        else
          throw const FormatException('Unsupported Recognize person record.'),
    ];
    people.sort(RecognizedPerson.compareByCount);
    return people;
  }

  @override
  Future<Uint8List> personPreview(
    Account account,
    RecognizedPerson person,
  ) async {
    final response = await _request(
      'GET',
      serverEndpoint(
        account.server,
        [
          'index.php',
          'apps',
          'memories',
          'api',
          'clusters',
          'recognize',
          'preview',
        ],
        {
          'name': person.id,
          if (person.cover != null) 'cover': person.cover!,
          if (person.coverEtag != null) 'cover_etag': person.coverEtag!,
        },
      ),
      account: account,
      headers: {'Accept': 'image/*'},
    );
    _expect(response, {200});
    if (response.bodyBytes.isEmpty) {
      throw const CloudException(
        'No face preview is available for this person.',
      );
    }
    return response.bodyBytes;
  }

  @override
  Future<PhotoLocation?> mapPosition(Account account) async {
    final response = await _request(
      'GET',
      serverEndpoint(
        account.server,
        ['index.php', 'apps', 'memories', 'api', 'map', 'init'],
        {'folder': '/', 'recursive': '1'},
      ),
      account: account,
      headers: {'Accept': 'application/json', 'OCS-APIRequest': 'true'},
    );
    _expect(response, {200});
    final data = jsonDecode(response.body);
    if (data is! Map<String, dynamic> || !data.containsKey('pos')) {
      throw const FormatException('Unsupported map position response.');
    }
    final position = data['pos'];
    if (position == null) return null;
    if (position is! Map<String, dynamic>) {
      throw const FormatException('Unsupported map position response.');
    }
    return parseNextcloudLocation(position);
  }

  @override
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  }) async {
    if (zoom < 0 || zoom > 22) {
      throw const FormatException('Map zoom must be between 0 and 22.');
    }
    final rows = await _memories(
      account,
      ['map', 'clusters'],
      {
        'bounds': bounds.query,
        'zoom': '$zoom',
        'folder': '/${path.join('/')}',
        'recursive': '1',
      },
    );
    return [
      for (final row in rows!)
        if (row is Map<String, dynamic>)
          parseNextcloudMapCluster(row)
        else
          throw const FormatException('Unsupported photo map cluster.'),
    ];
  }

  @override
  Future<TimelineResult?> timeline(Account account, TimelineQuery query) async {
    if (query.paged) {
      return _mediaPage(
        account,
        path: query.path,
        favorites: query.favorites,
        cursor: query.cursor,
        limit: query.limit,
        recursive: query.recursive,
      );
    }
    final bounds = query.mapBounds;
    if (bounds != null && bounds.isEmpty) {
      throw const FormatException('Choose a map area.');
    }
    final areas = bounds ?? <PhotoMapBounds?>[null];
    final ids = query.dayIds;
    if (ids == null) {
      final counts = <int, int>{};
      for (final area in areas) {
        final days = await timelineDays(
          account,
          path: query.path,
          recursive: query.recursive,
          favorites: query.favorites,
          optional: query.optional,
          person: query.person,
          mapBounds: area,
        );
        if (days == null) return null;
        if (bounds == null) return TimelineResult.index(days);
        for (final day in days) {
          counts.update(
            day.id,
            (count) => count + day.count,
            ifAbsent: () => day.count,
          );
        }
      }
      return TimelineResult.index([
        for (final id in counts.keys.toList()..sort((a, b) => b.compareTo(a)))
          TimelineDay(id, counts[id]!),
      ]);
    }
    final files = <String, CloudFile>{};
    for (final area in areas) {
      final result = await timelineDayFiles(
        account,
        ids,
        path: query.path,
        favorites: query.favorites,
        recursive: query.recursive,
        resolvePaths: query.resolvePaths,
        person: query.person,
        mapBounds: area,
      );
      if (bounds == null) return TimelineResult.items(result);
      for (final file in result) {
        files[file.key] = file;
      }
    }
    return TimelineResult.items(files.values.toList());
  }

  /// Thumbnails for many files in one streamed Memories request. Files whose
  /// preview is not generated yet are omitted; callers fetch those singly.
  @override
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  }) async {
    if (files.isEmpty) return [];
    if (files.length == 1) {
      return [await preview(account, files.single, size: size)];
    }
    if (files.any((file) => int.tryParse(file.id ?? '') == null)) {
      final result = <Uint8List>[];
      for (final file in files) {
        result.add(await preview(account, file, size: size));
      }
      return result;
    }
    final result = await multipreview(account, [
      for (final file in files) file.id!,
    ], size: size);
    return [for (final file in files) result[file.id]];
  }

  Future<Map<String, Uint8List>> multipreview(
    Account account,
    List<String> fileIds, {
    int size = 384,
  }) async {
    if (fileIds.isEmpty) return {};
    final response = await _request(
      'POST',
      serverEndpoint(account.server, [
        'index.php',
        'apps',
        'memories',
        'api',
        'image',
        'multipreview',
      ]),
      account: account,
      headers: {
        'Content-Type': 'application/json',
        'Accept': 'application/octet-stream',
      },
      body: jsonEncode({
        'files': [
          for (final id in fileIds)
            {
              'reqid': id,
              'fileid': int.parse(id),
              'x': size,
              'y': size,
              'a': '1',
            },
        ],
      }),
    );
    _expect(response, {200});
    return parseMultipreview(response.bodyBytes);
  }

  /// Parses `[1-byte header length][JSON header][image bytes]` records.
  static Map<String, Uint8List> parseMultipreview(Uint8List body) {
    final previews = <String, Uint8List>{};
    var offset = 0;
    while (offset < body.length) {
      final length = body[offset++];
      if (offset + length > body.length) {
        throw const FormatException('Truncated Memories preview header.');
      }
      final header =
          jsonDecode(utf8.decode(body.sublist(offset, offset + length))) as Map;
      offset += length;
      final size = header['len'];
      if (size is! int || size <= 0 || offset + size > body.length) {
        throw const FormatException('Truncated Memories preview.');
      }
      previews['${header['reqid']}'] = Uint8List.sublistView(
        body,
        offset,
        offset + size,
      );
      offset += size;
    }
    return previews;
  }

  Future<List<TimelineDay>?> timelineDays(
    Account account, {
    List<String> path = const [],
    bool recursive = true,
    bool favorites = false,
    bool optional = false,
    bool existenceOnly = false,
    RecognizedPerson? person,
    PhotoMapBounds? mapBounds,
  }) async {
    final rows = await _memories(
      account,
      ['days'],
      {
        'folder': '/${path.join('/')}',
        if (recursive) 'recursive': '1',
        if (favorites) 'fav': '1',
        'nopreload': '1',
        if (existenceOnly) 'limit': '1',
        if (person != null) 'recognize': '${account.userId}/${person.id}',
        if (mapBounds != null) 'mapbounds': mapBounds.query,
      },
      optional: optional,
    );
    if (rows == null) return null;
    return rows
        .map((r) => parseNextcloudDay((r as Map).cast<String, dynamic>()))
        .where((d) => d.count > 0)
        .toList();
  }

  Future<List<CloudFile>> timelineDayFiles(
    Account account,
    List<int> dayIds, {
    List<String> path = const [],
    bool favorites = false,
    bool recursive = true,
    bool resolvePaths = true,
    RecognizedPerson? person,
    PhotoMapBounds? mapBounds,
  }) async {
    if (dayIds.isEmpty) return [];
    final rows = await _memories(
      account,
      ['days', dayIds.join(',')],
      {
        'folder': '/${path.join('/')}',
        if (recursive) 'recursive': '1',
        if (favorites) 'fav': '1',
        'nopreload': '1',
        if (person != null) 'recognize': '${account.userId}/${person.id}',
        if (mapBounds != null) 'mapbounds': mapBounds.query,
      },
    );
    final metadata = <String, Map<String, dynamic>>{};
    for (final row in rows!) {
      final data = (row as Map).cast<String, dynamic>();
      final id = data['fileid'];
      if (id is! int || id <= 0 || data['dayid'] is! int) {
        throw const FormatException('Unsupported Memories photo record.');
      }
      metadata[id.toString()] = data;
    }
    if (!resolvePaths) {
      return [
        for (final MapEntry(key: id, value: data) in metadata.entries)
          _memoryFile(id, data),
      ];
    }
    final found = await resolveFileIds(account, metadata.keys.toList());
    return [
      for (final MapEntry(key: id, value: data) in metadata.entries)
        if (found[id] case final file?) withMemoryDate(file, data),
    ];
  }

  /// Applies the capture date and revision from a Memories day row.
  static CloudFile withMemoryDate(CloudFile file, Map<String, dynamic> data) =>
      file.withCaptureDate(
        DateTime.fromMillisecondsSinceEpoch(
          (int.tryParse(data['epoch']?.toString() ?? '') ??
                  (data['dayid'] as int) * 86400) *
              1000,
          isUtc: true,
        ),
        data['etag'] as String?,
        day: data['dayid'] as int,
        liveId: _liveId(data['liveid']),
      );

  static String? _liveId(Object? value) {
    final text = value?.toString() ?? '';
    return text.isEmpty ? null : text;
  }

  /// A grid-ready file built purely from a Memories row; its path is a
  /// placeholder until [resolveFileIds] finds the real location.
  static CloudFile _memoryFile(String id, Map<String, dynamic> data) {
    final name = data['basename']?.toString() ?? id;
    final video = data['isvideo'] == 1 || data['isvideo'] == true;
    final type = data['mimetype']?.toString();
    return withMemoryDate(
      CloudFile(
        path: [CloudFile.pendingRoot, id],
        name: name,
        isDirectory: false,
        contentType: type != null && type.contains('/')
            ? type
            : video
            ? 'video/mp4'
            : 'image/jpeg',
        size: data['size'] is int ? data['size'] as int : 0,
        id: id,
        favorite: data['isfavorite'] == 1 || data['isfavorite'] == true,
      ),
      data,
    );
  }

  /// Looks up real files for [ids] with a few concurrent search batches,
  /// never one request per photo.
  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) async {
    final batches = [
      for (var start = 0; start < ids.length; start += fileIdLimit)
        ids.skip(start).take(fileIdLimit).toList(),
    ];
    final found = <String, CloudFile>{};
    var next = 0;
    Future<void> worker() async {
      while (next < batches.length) {
        final batch = batches[next++];
        for (final file in (await searchPage(
          account,
          fileIds: batch,
          limit: batch.length,
        )).files) {
          if (file.id case final id?) found[id] = file;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _fileIdConcurrency && i < batches.length; i++)
        worker(),
    ]);
    return found;
  }

  @override
  Future<({List<CloudFile> covers, List<PhotoFolder> children})> photoFolder(
    Account account,
    PhotoFolder folder, {
    bool includeChildrenWithMedia = false,
  }) async {
    var covers = <CloudFile>[];
    var children = <PhotoFolder>[];
    Future<void> readCovers() async {
      final direct = (await timelineDays(
        account,
        path: folder.path,
        recursive: false,
        existenceOnly: true,
      ))!;
      if (direct.isNotEmpty) {
        covers = folder.previews.isNotEmpty
            ? folder.previews
            : await _timelineCover(account, folder.path, direct.first.id);
      }
    }

    Future<void> readChildren() async {
      final folders = await _timelineFolders(account, folder.path);
      children = folders.where((child) => child.previews.isNotEmpty).toList();
    }

    // The source always needs its children. Elsewhere, only walk through
    // grouping folders; opening an album includes its descendants already.
    if (includeChildrenWithMedia) {
      await Future.wait([readCovers(), readChildren()]);
    } else {
      await readCovers();
      if (covers.isEmpty) await readChildren();
    }
    return (covers: covers, children: children);
  }

  Future<List<PhotoFolder>> _timelineFolders(
    Account account,
    List<String> path,
  ) async {
    final rows = await _memories(
      account,
      ['folders', 'sub'],
      {'folder': '/${path.join('/')}'},
    );
    return rows!.map((row) {
      final data = (row as Map).cast<String, dynamic>();
      final name = data['name'] as String;
      validateName(name);
      final folder = [...path, name];
      final previews = (data['previews'] as List).map((value) {
        final item = (value as Map).cast<String, dynamic>();
        final id = item['fileid'].toString();
        return CloudFile(
          path: [...folder, 'cover-$id'],
          name: name,
          isDirectory: false,
          contentType: 'image/jpeg',
          id: id,
          etag: item['etag'] as String?,
        );
      }).toList();
      return PhotoFolder(folder, previews);
    }).toList();
  }

  Future<List<CloudFile>> _timelineCover(
    Account account,
    List<String> path,
    int day,
  ) async {
    final rows = await _memories(
      account,
      ['days', '$day'],
      {'folder': '/${path.join('/')}', 'limit': '1', 'nopreload': '1'},
    );
    return rows!.map((row) {
      final item = (row as Map).cast<String, dynamic>();
      return CloudFile(
        path: [...path, 'cover-${item['fileid']}'],
        name: path.lastOrNull ?? 'Photos',
        isDirectory: false,
        contentType: 'image/jpeg',
        id: item['fileid'].toString(),
        etag: item['etag'] as String?,
      );
    }).toList();
  }

  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) => _transfer(account, file, destination, copy: false);

  @override
  Future<void> copy(
    Account account,
    CloudFile file,
    List<String> destination,
  ) => _transfer(account, file, destination, copy: true);

  Future<void> _transfer(
    Account account,
    CloudFile file,
    List<String> destination, {
    required bool copy,
  }) async {
    if (destination.isEmpty || destination.any((s) => s == '.' || s == '..')) {
      throw const CloudException('Choose a valid destination.');
    }
    validateName(destination.last);
    if (file.isDirectory && pathStartsWith(destination, file.path)) {
      throw const CloudException('A folder cannot be placed inside itself.');
    }
    final response = await _request(
      copy ? 'COPY' : 'MOVE',
      davUri(account, file.path),
      account: account,
      headers: {
        'Destination': davUri(account, destination).toString(),
        'Overwrite': 'F',
      },
    );
    _expect(response, {201, 204});
  }

  @override
  Future<void> delete(Account account, CloudFile file) async {
    final revision = file.etag;
    final response = await _request(
      'DELETE',
      davUri(account, file.path),
      account: account,
      headers: {
        if (!file.isDirectory &&
            revision != null &&
            revision.isNotEmpty &&
            !revision.startsWith('W/'))
          'If-Match': revision.startsWith('"') ? revision : '"$revision"',
      },
    );
    if (response.statusCode == 412) {
      throw const CloudException(
        'The file changed on Nextcloud. Refresh before deleting it.',
        statusCode: 412,
      );
    }
    _expect(response, {204});
  }

  Uri _trashUri(Account account, List<String> path) => serverEndpoint(
    account.server,
    ['remote.php', 'dav', 'trashbin', account.userId, ...path],
  );

  @override
  Future<List<TrashEntry>> trash(Account account) async {
    final root = _trashUri(account, ['trash']);
    final response = await _request(
      'PROPFIND',
      root,
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body: '''
      <d:propfind xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
        <d:prop><nc:trashbin-filename/><nc:trashbin-original-location/><nc:trashbin-deletion-time/></d:prop>
      </d:propfind>''',
    );
    _expect(response, {207});
    final result = <TrashEntry>[];
    for (final item in XmlDocument.parse(
      response.body,
    ).findAllElements('response', namespaceUri: 'DAV:')) {
      final href = Uri.tryParse(
        item.getElement('href', namespaceUri: 'DAV:')?.innerText ?? '',
      );
      if (href == null ||
          (href.hasAuthority && href.origin != account.server.origin)) {
        continue;
      }
      final segments = href.pathSegments.where((s) => s.isNotEmpty).toList();
      if (!pathStartsWith(segments, root.pathSegments) ||
          segments.length != root.pathSegments.length + 1) {
        continue;
      }
      final key = segments.last;
      validateName(key);
      final props = item
          .findElements('propstat', namespaceUri: 'DAV:')
          .where(
            (p) => RegExp(r'\s200(?:\s|$)').hasMatch(
              p.getElement('status', namespaceUri: 'DAV:')?.innerText ?? '',
            ),
          )
          .expand((p) => p.findElements('prop', namespaceUri: 'DAV:'));
      String value(String name) =>
          props
              .expand(
                (p) => p.findElements(
                  name,
                  namespaceUri: 'http://nextcloud.org/ns',
                ),
              )
              .map((e) => e.innerText)
              .firstOrNull ??
          '';
      final name = value('trashbin-filename');
      if (name.isEmpty) continue;
      final time = int.tryParse(value('trashbin-deletion-time'));
      result.add(
        TrashEntry(
          key: key,
          name: name,
          originalPath: value('trashbin-original-location'),
          deleted: time == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(time * 1000),
        ),
      );
    }
    result.sort(
      (a, b) =>
          (b.deleted ?? DateTime(1970)).compareTo(a.deleted ?? DateTime(1970)),
    );
    return result;
  }

  @override
  Future<void> restore(Account account, TrashEntry entry) async {
    validateName(entry.key);
    final response = await _request(
      'MOVE',
      _trashUri(account, ['trash', entry.key]),
      account: account,
      headers: {
        // The virtual restore target requires DAV's default overwrite behavior.
        'Destination': _trashUri(account, ['restore', entry.key]).toString(),
      },
    );
    _expect(response, {201, 204});
  }

  /// Calls an OCS sharing endpoint and returns its `data`. Parameters go in
  /// the query for GET and in a form body for POST and PUT.
  Future<dynamic> _ocsSharing(
    Account account,
    String method,
    String endpoint, {
    String? id,
    Map<String, String> parameters = const {},
  }) async {
    final hasBody = method == 'POST' || method == 'PUT';
    final response = await _request(
      method,
      serverEndpoint(
        account.server,
        ['ocs', 'v2.php', 'apps', 'files_sharing', 'api', 'v1', endpoint, ?id],
        {'format': 'json', if (!hasBody) ...parameters},
      ),
      account: account,
      headers: {
        'OCS-APIRequest': 'true',
        'Accept': 'application/json',
        if (hasBody) 'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: hasBody ? Uri(queryParameters: parameters).query : null,
    );
    _expect(response, {200});
    final ocs =
        (jsonDecode(response.body) as Map<String, dynamic>)['ocs']
            as Map<String, dynamic>;
    if ((ocs['meta'] as Map<String, dynamic>)['status'] != 'ok') {
      throw const CloudException(
        'Nextcloud rejected the sharing request. Check server sharing policies.',
      );
    }
    return ocs['data'];
  }

  Future<dynamic> _sharesRequest(
    Account account,
    String method, {
    String? id,
    Map<String, String> parameters = const {},
  }) => _ocsSharing(account, method, 'shares', id: id, parameters: parameters);

  static const _read = 1;
  static const _update = 2;
  static const _create = 4;
  static const _delete = 8;

  /// What a recipient may do: view, or also change a file or add, change and
  /// delete inside a folder.
  static int _permissions({required bool folder, required bool canEdit}) =>
      !canEdit
      ? _read
      : folder
      ? _read | _update | _create | _delete
      : _read | _update;

  FileShare _share(Map<String, dynamic> data) {
    final type = data['share_type'].toString();
    final kind = switch (type) {
      '3' => ShareKind.link,
      '0' => ShareKind.user,
      '1' => ShareKind.group,
      _ => throw const CloudException('The server returned an unknown share.'),
    };
    Uri? url;
    if (kind == ShareKind.link) {
      url = Uri.parse(data['url'] as String);
      if (!url.hasAuthority || !['https', 'http'].contains(url.scheme)) {
        throw const CloudException('The server returned an invalid share URL.');
      }
    }
    final permissions = int.tryParse('${data['permissions']}') ?? _read;
    return FileShare(
      id: data['id'].toString(),
      kind: kind,
      isFolder: data['item_type'] == 'folder',
      url: url,
      recipient: kind == ShareKind.link ? null : data['share_with'] as String?,
      recipientName: kind == ShareKind.link
          ? null
          : (data['share_with_displayname'] as String?) ??
                data['share_with'] as String?,
      canEdit: permissions & _update != 0,
      passwordProtected: data['password'] != null && data['password'] != '',
      expiration: data['expiration'] as String?,
    );
  }

  @override
  Future<List<FileShare>> shares(Account account, CloudFile file) async {
    final data =
        await _sharesRequest(
              account,
              'GET',
              parameters: {'path': '/${file.path.join('/')}'},
            )
            as List<dynamic>;
    return [
      for (final item in data.cast<Map<String, dynamic>>())
        if (const {'0', '1', '3'}.contains(item['share_type'].toString()))
          _share(item),
    ];
  }

  @override
  Future<List<Sharee>> findSharees(
    Account account,
    String query, {
    required bool folder,
  }) async {
    final data =
        await _ocsSharing(
              account,
              'GET',
              'sharees',
              parameters: {
                'search': query,
                'itemType': folder ? 'folder' : 'file',
                'perPage': '15',
                'lookup': 'false',
              },
            )
            as Map<String, dynamic>;
    final found = <String, Sharee>{};
    void collect(Object? section, ShareKind kind) {
      for (final item in (section as List<dynamic>? ?? const [])) {
        final entry = item as Map<String, dynamic>;
        final value = entry['value'] as Map<String, dynamic>;
        final id = value['shareWith'] as String?;
        if (id == null || id == account.userId && kind == ShareKind.user) {
          continue;
        }
        found.putIfAbsent(
          '${kind.name}|$id',
          () => Sharee(
            kind: kind,
            id: id,
            name: (entry['label'] as String?) ?? id,
          ),
        );
      }
    }

    final exact = data['exact'] as Map<String, dynamic>? ?? const {};
    collect(exact['users'], ShareKind.user);
    collect(data['users'], ShareKind.user);
    collect(exact['groups'], ShareKind.group);
    collect(data['groups'], ShareKind.group);
    return found.values.toList();
  }

  @override
  Future<FileShare> shareWith(
    Account account,
    CloudFile file,
    Sharee sharee, {
    bool canEdit = false,
  }) async {
    if (sharee.kind == ShareKind.link) {
      throw ArgumentError('Use createLink for a public link.');
    }
    final data = await _sharesRequest(
      account,
      'POST',
      parameters: {
        'path': '/${file.path.join('/')}',
        'shareType': sharee.kind == ShareKind.group ? '1' : '0',
        'shareWith': sharee.id,
        'permissions':
            '${_permissions(folder: file.isDirectory, canEdit: canEdit)}',
      },
    );
    return _share(data as Map<String, dynamic>);
  }

  @override
  Future<FileShare> setShareEditable(
    Account account,
    FileShare share,
    bool canEdit,
  ) async {
    final data = await _sharesRequest(
      account,
      'PUT',
      id: share.id,
      parameters: {
        'permissions':
            '${_permissions(folder: share.isFolder, canEdit: canEdit)}',
      },
    );
    return _share(data as Map<String, dynamic>);
  }

  @override
  Future<List<List<String>>> incomingSharedFolders(Account account) async {
    final data =
        await _sharesRequest(
              account,
              'GET',
              parameters: {'shared_with_me': 'true'},
            )
            as List<dynamic>;
    final folders = <String, List<String>>{};
    for (final item in data.cast<Map<String, dynamic>>()) {
      if (item['item_type'] != 'folder' ||
          item['uid_owner'] == account.userId ||
          item['uid_file_owner'] == account.userId ||
          item['share_type'].toString() == '3') {
        continue;
      }
      final path = item['path'];
      if (path is! String || !path.startsWith('/')) {
        throw const FormatException('Unsupported incoming shared-folder path.');
      }
      final segments = path.split('/').where((s) => s.isNotEmpty).toList();
      if (segments.isEmpty) {
        throw const FormatException('Unsupported incoming shared-folder path.');
      }
      for (final segment in segments) {
        validateName(segment);
      }
      folders[segments.map(Uri.encodeComponent).join('/')] = segments;
    }
    return folders.values
        .where(
          (path) => !folders.values.any(
            (parent) =>
                parent.length < path.length && pathStartsWith(path, parent),
          ),
        )
        .toList();
  }

  @override
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  }) async {
    final data = await _sharesRequest(
      account,
      'POST',
      parameters: {
        'path': '/${file.path.join('/')}',
        'shareType': '3',
        'permissions': '$_read',
        if (password != null && password.isNotEmpty) 'password': password,
        if (expires != null)
          'expireDate': expires.toIso8601String().split('T').first,
      },
    );
    return _share(data as Map<String, dynamic>);
  }

  @override
  Future<void> revokeShare(Account account, FileShare share) async {
    await _sharesRequest(account, 'DELETE', id: share.id);
  }

  static List<CloudFile> parseFiles(String source, Account account) {
    final root = serverEndpoint(account.server, [
      'remote.php',
      'dav',
      'files',
      account.userId,
    ]).pathSegments;
    final document = XmlDocument.parse(source);
    final files = <CloudFile>[];
    for (final response in document.findAllElements(
      'response',
      namespaceUri: 'DAV:',
    )) {
      final href = response.getElement('href', namespaceUri: 'DAV:')?.innerText;
      if (href == null) continue;
      final uri = Uri.parse(href);
      if (uri.hasAuthority && uri.origin != account.server.origin) continue;
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.length < root.length) continue;
      if (List.generate(
        root.length,
        (i) => segments[i] == root[i],
      ).contains(false)) {
        continue;
      }
      final path = segments.sublist(root.length);
      if (path.isEmpty ||
          path.any((s) => s == '.' || s == '..' || s.contains('/'))) {
        continue;
      }
      final props = response
          .findElements('propstat', namespaceUri: 'DAV:')
          .where(
            (p) => RegExp(r'\s200(?:\s|$)').hasMatch(
              p.getElement('status', namespaceUri: 'DAV:')?.innerText ?? '',
            ),
          )
          .map((p) => p.getElement('prop', namespaceUri: 'DAV:'))
          .nonNulls
          .toList();
      String value(String name, [String ns = 'DAV:']) {
        for (final prop in props) {
          final value = prop.getElement(name, namespaceUri: ns);
          if (value != null) return value.innerText;
        }
        return '';
      }

      if (props.isEmpty) continue;
      final originalSeconds = int.tryParse(
        value('metadata-photos-original_date_time', 'http://nextcloud.org/ns'),
      );
      final sharing = _parseSharing(
        permissions: value('permissions', 'http://owncloud.org/ns'),
        mountRoot: value('is-mount-root', 'http://nextcloud.org/ns'),
        shared: props.any(
          (p) =>
              p
                  .getElement(
                    'share-types',
                    namespaceUri: 'http://owncloud.org/ns',
                  )
                  ?.findElements(
                    'share-type',
                    namespaceUri: 'http://owncloud.org/ns',
                  )
                  .isNotEmpty ??
              false,
        ),
      );
      files.add(
        CloudFile(
          path: path,
          name: path.last,
          isDirectory: props.any(
            (p) => p
                .findAllElements('collection', namespaceUri: 'DAV:')
                .isNotEmpty,
          ),
          contentType: value('getcontenttype'),
          size: int.tryParse(value('getcontentlength')) ?? 0,
          modified: _parseModified(value('getlastmodified')),
          taken:
              originalSeconds != null &&
                  originalSeconds > 0 &&
                  originalSeconds <= 253402300799
              ? DateTime.fromMillisecondsSinceEpoch(
                  originalSeconds * 1000,
                  isUtc: true,
                )
              : null,
          id: value('fileid', 'http://owncloud.org/ns').isEmpty
              ? null
              : value('fileid', 'http://owncloud.org/ns'),
          favorite: value('favorite', 'http://owncloud.org/ns') == '1',
          etag: value('getetag').isEmpty ? null : value('getetag'),
          sharing: sharing,
          permissions: _filePermissions(
            value('permissions', 'http://owncloud.org/ns'),
          ),
        ),
      );
    }
    return files;
  }

  /// Maps Nextcloud's permission letters (`D` delete, `N` rename, `V` move) to
  /// provider-neutral flags. An empty string means the server did not say.
  static FilePermissions? _filePermissions(String letters) {
    if (letters.isEmpty) return null;
    return FilePermissions(
      canDelete: letters.contains('D'),
      canRename: letters.contains('N'),
      canMove: letters.contains('V'),
    );
  }

  /// A share the server made for this account shows an `S` in the permission
  /// string on everything inside it, so only the folder it was mounted at
  /// counts; a server that does not say which is the mount root is trusted.
  static Sharing _parseSharing({
    required String permissions,
    required String mountRoot,
    required bool shared,
  }) {
    if (permissions.contains('S') && mountRoot != 'false') {
      return Sharing.withMe;
    }
    return shared ? Sharing.byMe : Sharing.none;
  }

  static DateTime? _parseModified(String modified) {
    final parts = modified.split(' ');
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    if (parts.length != 6) return null;
    final month = months.indexOf(parts[2]) + 1;
    final day = int.tryParse(parts[1]);
    final year = int.tryParse(parts[3]);
    final time = parts[4].split(':').map(int.tryParse).toList();
    if (month > 0 &&
        day != null &&
        year != null &&
        time.length == 3 &&
        !time.contains(null)) {
      return DateTime.utc(year, month, day, time[0]!, time[1]!, time[2]!);
    }
    return null;
  }

  @override
  Future<void> createFolder(Account account, List<String> path) async {
    validateName(path.last);
    final response = await _request(
      'MKCOL',
      davUri(account, path),
      account: account,
    );
    _expect(response, {201});
  }

  @override
  Future<void> setFavorite(Account account, CloudFile file, bool value) async {
    final response = await _request(
      'PROPPATCH',
      davUri(account, file.path),
      account: account,
      headers: {'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '''
        <d:propertyupdate xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:set><d:prop><oc:favorite>${value ? 1 : 0}</oc:favorite></d:prop></d:set>
        </d:propertyupdate>
      ''',
    );
    _expect(response, {207});
    final statuses = XmlDocument.parse(response.body)
        .findAllElements('status', namespaceUri: 'DAV:')
        .map((element) => element.innerText)
        .toList();
    if (statuses.isEmpty ||
        statuses.any((s) => !RegExp(r'\s200(?:\s|$)').hasMatch(s))) {
      throw const CloudException('The server could not update this favorite.');
    }
  }

  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) async {
    validateName(path.last);
    final request = _UploadRequest(davUri(account, path), bytes)
      ..contentLength = size
      ..followRedirects = false
      ..headers.addAll({
        'Authorization': account.authorization,
        'Content-Type': 'application/octet-stream',
        if (replacing == null)
          'If-None-Match': '*'
        else
          'If-Match': replacing.startsWith('"') ? replacing : '"$replacing"',
        'User-Agent': 'ncloud/0.5.5',
        // The server checks the content against this and keeps it.
        'OC-Checksum': ?sha1 == null ? null : 'SHA1:$sha1',
        'X-OC-Mtime': ?modified == null
            ? null
            : '${modified.millisecondsSinceEpoch ~/ 1000}',
      });
    // A slow link needs time in proportion to the file: allow for 256 KB/s.
    final allowance = Duration(seconds: math.max(600, size ~/ 262144));
    try {
      final response = await http.Response.fromStream(
        await _transport.send(request).timeout(allowance),
      ).timeout(_timeout);
      _expect(response, {201, 204});
      return UploadResult(
        etag: response.headers['oc-etag'] ?? response.headers['etag'],
        fileId: response.headers['oc-fileid'],
      );
    } on TimeoutException {
      throw const CloudException(
        'Upload timed out. It will be retried.',
        retryable: true,
      );
    } on http.ClientException {
      throw const CloudException(
        'Upload interrupted. It will be retried.',
        retryable: true,
      );
    }
  }

  /// The folder on the server that holds the pieces of one upload. Its name is
  /// worked out from what is being uploaded and where, so a later try, or a
  /// later run, finds the pieces an earlier one left.
  Uri _uploadFolder(Account account, List<String> path, String sha1, int size) {
    final id = crypto.sha1
        .convert(utf8.encode('ncloud|$sha1|$size|${path.join('/')}'))
        .toString();
    return serverEndpoint(account.server, [
      'remote.php',
      'dav',
      'uploads',
      account.userId,
      'ncloud-$id',
    ]);
  }

  Future<http.Response> _uploadCall(
    http.BaseRequest request,
    Duration allowance,
  ) async {
    try {
      return await http.Response.fromStream(
        await _transport.send(request).timeout(allowance),
      ).timeout(allowance);
    } on TimeoutException {
      throw const CloudException(
        'Upload timed out. It will be retried.',
        retryable: true,
      );
    } on http.ClientException {
      throw const CloudException(
        'Upload interrupted. It will be retried.',
        retryable: true,
      );
    } on SocketException {
      throw const CloudException(
        'Upload interrupted. It will be retried.',
        retryable: true,
      );
    }
  }

  /// The pieces of an upload that are on the server, by name, with their size.
  Future<Map<String, int>> _uploadedPieces(Account account, Uri folder) async {
    final response = await _request(
      'PROPFIND',
      folder,
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body:
          '<d:propfind xmlns:d="DAV:"><d:prop><d:getcontentlength/></d:prop></d:propfind>',
    );
    if (response.statusCode == 404) return {};
    _expect(response, {207});
    final pieces = <String, int>{};
    for (final item in XmlDocument.parse(
      response.body,
    ).findAllElements('response', namespaceUri: 'DAV:')) {
      final href =
          item.getElement('href', namespaceUri: 'DAV:')?.innerText ?? '';
      final name = Uri.decodeComponent(
        href.split('/').lastWhere((p) => p.isNotEmpty, orElse: () => ''),
      );
      final size = int.tryParse(
        item
                .findAllElements('getcontentlength', namespaceUri: 'DAV:')
                .firstOrNull
                ?.innerText ??
            '',
      );
      if (RegExp(r'^\d{5}$').hasMatch(name) && size != null) {
        pieces[name] = size;
      }
    }
    return pieces;
  }

  @override
  Future<UploadResult> uploadResumable(
    Account account,
    List<String> path,
    Stream<List<int>> Function(int start, int end) read,
    int size, {
    required String sha1,
    DateTime? modified,
    void Function(int sent)? onProgress,
  }) async {
    var piece = chunkBytes;
    while (true) {
      try {
        return await _uploadPieces(
          account,
          path,
          read,
          size,
          sha1: sha1,
          modified: modified,
          onProgress: onProgress,
          pieceBytes: piece,
        );
      } on CloudException catch (error) {
        // The server refuses a piece as too large: its limit is below this piece
        // size. The partial upload is discarded and sent again in smaller pieces.
        if (error.statusCode != 413 || piece ~/ 2 < minPieceBytes) rethrow;
        await _request(
          'DELETE',
          _uploadFolder(account, path, sha1, size),
          account: account,
        );
        piece ~/= 2;
      }
    }
  }

  Future<UploadResult> _uploadPieces(
    Account account,
    List<String> path,
    Stream<List<int>> Function(int start, int end) read,
    int size, {
    required String sha1,
    DateTime? modified,
    void Function(int sent)? onProgress,
    required int pieceBytes,
  }) async {
    validateName(path.last);
    // Something is already there: a name that is taken, or an earlier try whose
    // join finished after its answer was lost. Either way nothing is sent, and
    // the caller decides whether it is the same file or needs another name.
    if (await stat(account, path) != null) {
      throw const CloudException('exists', statusCode: 412);
    }
    final folder = _uploadFolder(account, path, sha1, size);
    final destination = davUri(account, path).toString();
    final headers = {
      'Authorization': account.authorization,
      'User-Agent': 'ncloud/0.5.5',
      'Destination': destination,
      'OC-Total-Length': '$size',
    };
    // An upload that is already started answers 405, which is what a later try
    // expects; the pieces it already holds are listed next.
    final made = await _request(
      'MKCOL',
      folder,
      account: account,
      headers: {'Destination': destination, 'OC-Total-Length': '$size'},
    );
    _expect(made, {201, 405});
    final have = await _uploadedPieces(account, folder);
    final pieces = (size + pieceBytes - 1) ~/ pieceBytes;
    for (var index = 0; index < pieces; index++) {
      final start = index * pieceBytes;
      final end = math.min(size, start + pieceBytes);
      final name = (index + 1).toString().padLeft(5, '0');
      if (have[name] == end - start) {
        onProgress?.call(end);
        continue;
      }
      var counted = 0;
      final request =
          _UploadRequest(
              Uri.parse('$folder/$name'),
              read(start, end).map((chunk) {
                counted += chunk.length;
                onProgress?.call(start + counted);
                return chunk;
              }),
            )
            ..contentLength = end - start
            ..followRedirects = false
            ..headers.addAll({
              ...headers,
              'Content-Type': 'application/octet-stream',
            });
      final response = await _uploadCall(
        request,
        Duration(seconds: math.max(300, (end - start) ~/ 131072)),
      );
      _expect(response, {201, 204});
    }
    // The pieces are joined into the file on the server. The server refuses to
    // replace an existing file ("Overwrite: F") and checks the total length.
    final join = http.Request('MOVE', Uri.parse('$folder/.file'))
      ..followRedirects = false
      ..headers.addAll({
        ...headers,
        'Overwrite': 'F',
        'OC-Checksum': 'SHA1:$sha1',
        'X-OC-Mtime': ?modified == null
            ? null
            : '${modified.millisecondsSinceEpoch ~/ 1000}',
      });
    try {
      final response = await _uploadCall(
        join,
        Duration(seconds: math.max(600, size ~/ (5 * 1024 * 1024))),
      );
      _expect(response, {201, 204});
      onProgress?.call(size);
      return UploadResult(
        etag: response.headers['oc-etag'] ?? response.headers['etag'],
        fileId: response.headers['oc-fileid'],
      );
    } on CloudException catch (error) {
      // The destination exists, so the pieces are of no use.
      if (error.statusCode == 412) {
        try {
          await _request('DELETE', folder, account: account);
        } on Object {
          // The server clears abandoned uploads by itself.
        }
      }
      // A timeout or a gateway error does not mean the join failed: the server
      // often carries on after the proxy gave up. Look for the finished file.
      if (error.retryable) {
        for (var check = 0; check < joinChecks; check++) {
          await Future<void>.delayed(joinCheckEvery);
          final done = await _joined(account, path, size, sha1);
          if (done != null) {
            onProgress?.call(size);
            return done;
          }
        }
      }
      rethrow;
    }
  }

  /// The file at [path] as an upload result, if it is there with this size and
  /// fingerprint; otherwise null.
  Future<UploadResult?> _joined(
    Account account,
    List<String> path,
    int size,
    String sha1,
  ) async {
    try {
      final found = await stat(account, path);
      if (found == null ||
          found.isDirectory ||
          found.size != size ||
          (found.sha1 != null && found.sha1 != sha1)) {
        return null;
      }
      return UploadResult(etag: found.etag);
    } on CloudException {
      return null;
    }
  }

  @override
  Future<RemoteStat?> stat(Account account, List<String> path) async {
    final response = await _request(
      'PROPFIND',
      davUri(account, path),
      account: account,
      headers: {'Depth': '0', 'Content-Type': 'application/xml; charset=utf-8'},
      body: '''
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/><oc:checksums/></d:prop>
        </d:propfind>
      ''',
    );
    if (response.statusCode == 404) return null;
    _expect(response, {207});
    final document = XmlDocument.parse(response.body);
    final props = document
        .findAllElements('prop', namespaceUri: 'DAV:')
        .firstOrNull;
    if (props == null) return null;
    String? text(String name, [String ns = 'DAV:']) =>
        props.getElement(name, namespaceUri: ns)?.innerText;
    final sha1 = _sha1Of(props);
    return RemoteStat(
      isDirectory: props
          .findAllElements('collection', namespaceUri: 'DAV:')
          .isNotEmpty,
      size: int.tryParse(text('getcontentlength') ?? '') ?? 0,
      etag: text('getetag'),
      sha1: sha1,
    );
  }

  @override
  Future<ChecksumListing> checksumListing(
    Account account,
    List<String> path,
  ) async {
    final response = await _request(
      'PROPFIND',
      davUri(account, path),
      account: account,
      headers: {'Depth': '1', 'Content-Type': 'application/xml; charset=utf-8'},
      body: '''
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:prop><d:resourcetype/><d:getetag/><d:getcontentlength/><d:getlastmodified/><oc:checksums/></d:prop>
        </d:propfind>
      ''',
    );
    _expect(response, {207});
    final body = response.body;
    if (body.length < 256 * 1024) {
      return parseChecksumListing(body, account, path);
    }
    return Isolate.run(() => parseChecksumListing(body, account, path));
  }

  /// Reads a Depth 1 listing of [path]: the folder's own revision, its files
  /// with their stored SHA-1s, and its subfolders. Paths outside the account's
  /// files are skipped, as in [parseFiles].
  static ChecksumListing parseChecksumListing(
    String source,
    Account account,
    List<String> path,
  ) {
    final root = serverEndpoint(account.server, [
      'remote.php',
      'dav',
      'files',
      account.userId,
    ]).pathSegments;
    String? revision;
    final files = <RemoteChecksum>[];
    final folders = <List<String>>[];
    for (final response in XmlDocument.parse(
      source,
    ).findAllElements('response', namespaceUri: 'DAV:')) {
      final href = response.getElement('href', namespaceUri: 'DAV:')?.innerText;
      if (href == null) continue;
      final uri = Uri.parse(href);
      if (uri.hasAuthority && uri.origin != account.server.origin) continue;
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      if (segments.length < root.length) continue;
      if (List.generate(
        root.length,
        (i) => segments[i] == root[i],
      ).contains(false)) {
        continue;
      }
      final entry = segments.sublist(root.length);
      if (entry.any((s) => s == '.' || s == '..' || s.contains('/'))) {
        continue;
      }
      final prop = response
          .findElements('propstat', namespaceUri: 'DAV:')
          .where(
            (p) => RegExp(r'\s200(?:\s|\$)').hasMatch(
              p.getElement('status', namespaceUri: 'DAV:')?.innerText ?? '',
            ),
          )
          .map((p) => p.getElement('prop', namespaceUri: 'DAV:'))
          .nonNulls
          .firstOrNull;
      if (prop == null) continue;
      if (entry.length == path.length && pathStartsWith(entry, path)) {
        revision = prop.getElement('getetag', namespaceUri: 'DAV:')?.innerText;
        continue;
      }
      if (entry.length != path.length + 1 || !pathStartsWith(entry, path)) {
        continue;
      }
      final isFolder =
          prop
              .getElement('resourcetype', namespaceUri: 'DAV:')
              ?.findElements('collection', namespaceUri: 'DAV:')
              .isNotEmpty ??
          false;
      if (isFolder) {
        folders.add(entry);
      } else {
        final length = int.tryParse(
          prop
                  .getElement('getcontentlength', namespaceUri: 'DAV:')
                  ?.innerText ??
              '',
        );
        final changed = prop
            .getElement('getlastmodified', namespaceUri: 'DAV:')
            ?.innerText;
        files.add(
          RemoteChecksum(
            entry,
            _sha1Of(prop),
            etag: prop
                .getElement('getetag', namespaceUri: 'DAV:')
                ?.innerText
                .trim(),
            size: length ?? -1,
            modified: changed == null ? null : _httpDate(changed),
          ),
        );
      }
    }
    return ChecksumListing(revision: revision, files: files, folders: folders);
  }

  /// A WebDAV date (RFC 1123), or null when it cannot be read.
  static DateTime? _httpDate(String text) {
    try {
      return HttpDate.parse(text.trim());
    } on HttpException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// The SHA-1 the server holds for a file, from its `oc:checksums` property.
  static String? _sha1Of(XmlElement prop) => prop
      .getElement('checksums', namespaceUri: 'http://owncloud.org/ns')
      ?.findAllElements('checksum', namespaceUri: 'http://owncloud.org/ns')
      .expand((e) => e.innerText.split(RegExp(r'\s+')))
      .where((value) => value.toUpperCase().startsWith('SHA1:'))
      .map((value) => value.substring(5).toLowerCase())
      .firstOrNull;

  @override
  Future<void> ensureFolder(Account account, List<String> path) async {
    validateName(path.last);
    final response = await _request(
      'MKCOL',
      davUri(account, path),
      account: account,
    );
    // 405 means it is already there.
    _expect(response, {201, 405});
  }

  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision.isEmpty) {
      throw const CloudException('A file revision is required for safe sync.');
    }
    if (expectedRevision?.startsWith('W/') == true) {
      throw const CloudException(
        'Safe sync requires a strong server file revision.',
      );
    }
    file = await _fileForAction(account, file);
    final request = http.Request('GET', fileUri(account, file))
      ..followRedirects = false
      ..headers['Authorization'] = account.authorization;
    if (expectedRevision != null) {
      request.headers['If-Match'] = expectedRevision.startsWith('"')
          ? expectedRevision
          : '"$expectedRevision"';
    }
    try {
      final response = await _transport.send(request).timeout(_timeout);
      if (response.statusCode != 200) {
        await response.stream.drain<void>().timeout(_timeout);
        throw statusError(response.statusCode);
      }
      return CloudDownload(
        expectedRevision == null ? file : file.withRevision(expectedRevision),
        response.stream,
      );
    } on TimeoutException {
      throw CloudException(
        expectedRevision == null
            ? 'Download timed out. Please try again.'
            : 'Sync download timed out. Run again to resume.',
      );
    } on http.ClientException {
      throw CloudException(
        expectedRevision == null
            ? 'Download interrupted. Check your connection.'
            : 'Sync download interrupted. Run again to resume.',
      );
    }
  }

  Future<Uint8List> preview(
    Account account,
    CloudFile file, {
    int size = 384,
  }) async {
    if (size < 1 || size > 2048) {
      throw ArgumentError.value(size, 'size', 'Must be between 1 and 2048');
    }
    if (_activePreviews >= 4) {
      final ready = Completer<void>();
      _previewQueue.add(ready);
      await ready.future;
    } else {
      _activePreviews++;
    }
    try {
      if (file.id == null) {
        throw const CloudException(
          'No preview is available. Download the original to view this file.',
        );
      }
      for (var attempt = 0; ; attempt++) {
        final uri = serverEndpoint(
          account.server,
          ['index.php', 'core', 'preview'],
          {'fileId': file.id!, 'x': '$size', 'y': '$size', 'a': 'true'},
        );
        final request = http.Request('GET', uri)
          ..followRedirects = false
          ..headers['Authorization'] = account.authorization;
        final response = await _transport.send(request).timeout(_timeout);
        if (response.statusCode != 200) {
          await response.stream.drain<void>().timeout(_timeout);
          if (attempt == 0 &&
              const {429, 502, 503, 504}.contains(response.statusCode)) {
            final seconds = int.tryParse(response.headers['retry-after'] ?? '');
            if (seconds == null || seconds <= 3) {
              await Future<void>.delayed(
                Duration(seconds: (seconds ?? 1).clamp(1, 3)),
              );
              continue;
            }
          }
          throw statusError(response.statusCode);
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response.stream.timeout(_timeout)) {
          bytes.add(chunk);
          if (bytes.length > 8 * 1024 * 1024) {
            throw const CloudException('The preview is too large to display.');
          }
        }
        final result = bytes.takeBytes();
        if (result.isEmpty) {
          throw const CloudException('The server returned an empty preview.');
        }
        return result;
      }
    } on TimeoutException {
      throw const CloudException('Preview timed out. Tap to retry.');
    } on http.ClientException {
      throw const CloudException('Preview unavailable. Tap to retry.');
    } finally {
      // Newest first: after a fast scroll the tiles now on screen were
      // requested last.
      if (_previewQueue.isNotEmpty) {
        _previewQueue.removeLast().complete();
      } else {
        _activePreviews--;
      }
    }
  }
}

class _UploadRequest extends http.BaseRequest {
  _UploadRequest(Uri uri, this.bytes) : super('PUT', uri);
  final Stream<List<int>> bytes;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(bytes);
  }
}
