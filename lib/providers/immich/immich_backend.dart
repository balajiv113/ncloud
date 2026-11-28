import 'dart:convert';
import 'dart:typed_data';

import '../../core/cloud/cloud_backend.dart';
import '../../discovery_models.dart';
import '../../models.dart';
import 'immich_client.dart';

/// An Immich account: the server and the API key that signs in to it.
class ImmichAccount extends Account {
  const ImmichAccount({
    required this.server,
    required this.apiKey,
    required this.userId,
    required this.displayName,
  });

  final Uri server;
  final String apiKey;
  final String userId;
  @override
  final String displayName;

  @override
  String get storageKey => '$server|$userId';
  @override
  String get serverLabel => server.toString();
  @override
  List<String>? get photoRoot => null;
  @override
  Account withPhotoRoot(List<String> path) => this;

  @override
  String encode() => jsonEncode({
    'provider': 'immich',
    'server': server.toString(),
    'apiKey': apiKey,
    'userId': userId,
    'displayName': displayName,
  });

  static ImmichAccount decode(String value) {
    final json = jsonDecode(value) as Map<String, dynamic>;
    if (json['provider'] != 'immich') {
      throw const CloudException(
        'This saved account is not an Immich account.',
      );
    }
    return ImmichAccount(
      server: Uri.parse(json['server'] as String),
      apiKey: json['apiKey'] as String,
      userId: json['userId'] as String,
      displayName: json['displayName'] as String,
    );
  }
}

/// Photos from an Immich server, through the app's provider contract. Immich has
/// no folders, shares, people, or trash in the sense the app uses, so those
/// operations report that they are not supported, and the capabilities say so.
class ImmichBackend implements CloudBackend, CloudDescribed {
  ImmichBackend({ImmichClient Function(ImmichAccount account)? clientFor})
    : _clientFor = clientFor ?? _defaultClient;

  final ImmichClient Function(ImmichAccount account) _clientFor;
  static ImmichClient _defaultClient(ImmichAccount account) =>
      ImmichClient(server: account.server, apiKey: account.apiKey);

  /// Immich's photos, with deletion to the server trash and favorites. Albums
  /// are not mapped yet, so they are reported as absent.
  @override
  CloudCapabilities get capabilities =>
      const CloudCapabilities(photos: true, deleteFiles: true);

  static const _root = 'Immich';

  static ImmichAccount _immich(Account account) {
    if (account is ImmichAccount) return account;
    throw const CloudException('This account is not an Immich account.');
  }

  Never _unsupported(String what) =>
      throw CloudException('Immich does not support $what.');

  @override
  void close() {}

  @override
  Account restoreAccount(String value) => ImmichAccount.decode(value);

  @override
  Future<Account> authenticate(
    Uri server,
    String loginName,
    String appPassword,
  ) async {
    final client = _clientFor(
      ImmichAccount(
        server: server,
        apiKey: appPassword,
        userId: '',
        displayName: '',
      ),
    );
    try {
      final me = await client.me();
      return ImmichAccount(
        server: server,
        apiKey: appPassword,
        userId: me['id'] as String,
        displayName: (me['name'] as String?) ?? loginName,
      );
    } on ImmichException catch (e) {
      throw CloudException(
        'The Immich server did not accept the API key.',
        statusCode: e.statusCode,
      );
    } finally {
      client.close();
    }
  }

  @override
  Future<TimelineResult?> timeline(Account account, TimelineQuery query) async {
    // Only paged reads are served; an indexed timeline is not available, so the
    // app falls back to paging.
    if (!query.paged) return null;
    final immich = _immich(account);
    final client = _clientFor(immich);
    try {
      final months = await client.timelineBuckets();
      var index = int.tryParse(query.cursor ?? '') ?? 0;
      final items = <CloudFile>[];
      while (index < months.length && items.length < query.limit) {
        final bucket = await client.timelineBucket(months[index].timeBucket);
        for (var i = 0; i < bucket.ids.length; i++) {
          items.add(_file(bucket, i));
        }
        index++;
      }
      return TimelineResult.page(
        items,
        index < months.length ? '$index' : null,
      );
    } finally {
      client.close();
    }
  }

  CloudFile _file(ImmichBucket bucket, int index) {
    final id = bucket.ids[index];
    final isImage = index < bucket.isImage.length
        ? bucket.isImage[index]
        : true;
    final favorite =
        index < bucket.isFavorite.length && bucket.isFavorite[index];
    final created = index < bucket.fileCreatedAt.length
        ? DateTime.tryParse('${bucket.fileCreatedAt[index]}Z')
        : null;
    return CloudFile(
      path: [_root, id],
      name: '$id.${isImage ? 'jpg' : 'mp4'}',
      isDirectory: false,
      contentType: isImage ? 'image/jpeg' : 'video/mp4',
      id: id,
      favorite: favorite,
      taken: created,
    );
  }

  @override
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  }) async {
    final client = _clientFor(_immich(account));
    try {
      final result = <Uint8List?>[];
      for (final file in files) {
        try {
          result.add(await client.thumbnail(file.id!));
        } on Object {
          result.add(null);
        }
      }
      return result;
    } finally {
      client.close();
    }
  }

  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    final client = _clientFor(_immich(account));
    final bytes = await client.original(file.id!);
    client.close();
    return CloudDownload(file, Stream.value(bytes));
  }

  @override
  Future<PlaybackSource> playbackSource(Account account, CloudFile file) async {
    final immich = _immich(account);
    final client = _clientFor(immich);
    try {
      return (uri: client.originalUri(file.id!), headers: client.authHeaders);
    } finally {
      client.close();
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
    final client = _clientFor(_immich(account));
    try {
      final data = Uint8List.fromList([
        for (final chunk in await bytes.toList()) ...chunk,
      ]);
      final created = modified ?? DateTime.now();
      final id = await client.upload(
        deviceAssetId: sha1 ?? '${path.join('/')}-$size',
        deviceId: 'ncloud',
        created: created,
        modified: created,
        filename: path.last,
        bytes: data,
      );
      return UploadResult(fileId: id);
    } finally {
      client.close();
    }
  }

  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) async {
    final client = _clientFor(_immich(account));
    try {
      final found = <String, CloudFile>{};
      for (final id in ids) {
        try {
          final asset = await client.asset(id);
          found[id] = CloudFile(
            path: [_root, id],
            name: asset['originalFileName'] as String? ?? id,
            isDirectory: false,
            contentType: (asset['type'] as String?) == 'VIDEO'
                ? 'video/mp4'
                : 'image/jpeg',
            size: 0,
            id: id,
            favorite: asset['isFavorite'] as bool? ?? false,
          );
        } on ImmichException {
          continue;
        }
      }
      return found;
    } finally {
      client.close();
    }
  }

  @override
  Future<void> setFavorite(Account account, CloudFile file, bool value) async {
    final client = _clientFor(_immich(account));
    try {
      await client.setFavorite([file.id!], value: value);
    } finally {
      client.close();
    }
  }

  @override
  Future<void> delete(Account account, CloudFile file) async {
    final client = _clientFor(_immich(account));
    try {
      await client.trash([file.id!]);
    } finally {
      client.close();
    }
  }

  @override
  Stream<Set<String>?> changes(Account account) => Stream.value(null);

  @override
  Future<List<CloudAlbum>> albums(
    Account account, {
    bool shared = false,
  }) async => const [];

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async => _unsupported('folders');

  @override
  Future<Uint8List> livePhotoVideo(Account account, CloudFile file) async =>
      _unsupported('Live Photo videos');

  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async => _unsupported('moving files');

  @override
  Future<void> copy(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async => _unsupported('copying files');

  @override
  Future<void> createFolder(Account account, List<String> path) async =>
      _unsupported('folders');

  @override
  Future<void> ensureFolder(Account account, List<String> path) async =>
      _unsupported('folders');

  @override
  Future<RemoteStat?> stat(Account account, List<String> path) async =>
      _unsupported('folders');

  @override
  Future<List<TrashEntry>> trash(Account account) async =>
      _unsupported('trash');

  @override
  Future<void> restore(Account account, TrashEntry entry) async =>
      _unsupported('trash');

  @override
  Future<LoginFlow> startLogin(Uri server) async =>
      _unsupported('browser sign-in; use an API key');

  @override
  Future<Account?> pollLogin(Uri server, LoginFlow flow) async =>
      _unsupported('browser sign-in; use an API key');

  @override
  Future<List<CloudAlbumMember>> albumFiles(
    Account account,
    CloudAlbum album,
  ) async => _unsupported('albums');

  @override
  Future<List<List<String>>> incomingSharedFolders(Account account) async =>
      _unsupported('sharing');

  @override
  Future<List<RecognizedPerson>?> people(
    Account account, {
    List<String> path = const [],
    bool optional = false,
  }) async => null;

  @override
  Future<Uint8List> personPreview(
    Account account,
    RecognizedPerson person,
  ) async => _unsupported('people');

  @override
  Future<PhotoLocation?> mapPosition(Account account) async => null;

  @override
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  }) async => const [];

  @override
  Future<({List<CloudFile> covers, List<PhotoFolder> children})> photoFolder(
    Account account,
    PhotoFolder folder, {
    bool includeChildrenWithMedia = false,
  }) async => _unsupported('folders');

  @override
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  }) async => _unsupported('sharing');

  @override
  Future<List<Sharee>> findSharees(
    Account account,
    String query, {
    required bool folder,
  }) async => _unsupported('sharing');

  @override
  Future<FileShare> shareWith(
    Account account,
    CloudFile file,
    Sharee sharee, {
    bool canEdit = false,
  }) async => _unsupported('sharing');

  @override
  Future<FileShare> setShareEditable(
    Account account,
    FileShare share,
    bool canEdit,
  ) async => _unsupported('sharing');

  @override
  Future<void> revokeShare(Account account, FileShare share) async =>
      _unsupported('sharing');

  @override
  Future<List<FileShare>> shares(Account account, CloudFile file) async =>
      _unsupported('sharing');
}
