import 'dart:convert';
import 'dart:typed_data';

import '../core/cloud/cloud_backend.dart';
import '../discovery_models.dart';
import '../models.dart';
import 'immich/immich_backend.dart';

/// Sends each call to the provider that owns its account, so one app can hold
/// accounts of several providers. Sign-in and saved-account decoding dispatch
/// on the provider named in the data.
class RoutingCloudBackend
    implements CloudBackend, CloudDescribed, CloudSearch, CloudChecksums {
  RoutingCloudBackend({required this.nextcloud, required this.immich});

  final CloudBackend nextcloud;
  final CloudBackend immich;

  CloudBackend _pick(Account account) =>
      account is ImmichAccount ? immich : nextcloud;

  @override
  void close() {
    nextcloud.close();
    immich.close();
  }

  @override
  Account restoreAccount(String value) {
    final json = jsonDecode(value) as Map<String, dynamic>;
    return json['provider'] == 'immich'
        ? immich.restoreAccount(value)
        : nextcloud.restoreAccount(value);
  }

  /// Signs in to a Nextcloud server with a login and an app password.
  @override
  Future<Account> authenticate(
    Uri server,
    String loginName,
    String appPassword,
  ) => nextcloud.authenticate(server, loginName, appPassword);

  /// Signs in to an Immich server with an API key.
  Future<Account> authenticateImmich(Uri server, String apiKey) =>
      immich.authenticate(server, '', apiKey);

  @override
  Future<LoginFlow> startLogin(Uri server) => nextcloud.startLogin(server);

  @override
  Future<Account?> pollLogin(Uri server, LoginFlow flow) =>
      nextcloud.pollLogin(server, flow);

  @override
  Future<ChecksumListing> checksumListing(
    Account account,
    List<String> path,
  ) async => switch (_pick(account)) {
    final CloudChecksums provider => provider.checksumListing(account, path),
    _ => throw const CloudException('This account has no checksum listing.'),
  };

  @override
  CloudCapabilities get capabilities => CloudCapabilities.all;

  @override
  Future<List<CloudFile>> search(
    Account account,
    CloudSearchQuery query,
  ) async => switch (_pick(account)) {
    final CloudSearch searcher => searcher.search(account, query),
    _ => const <CloudFile>[],
  };

  @override
  Future<PlaybackSource> playbackSource(Account account, CloudFile file) =>
      _pick(account).playbackSource(account, file);
  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) => _pick(account).listFolder(account, path, metadataOnly: metadataOnly);
  @override
  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  ) => _pick(account).resolveFileIds(account, ids);
  @override
  Future<List<CloudAlbum>> albums(Account account, {bool shared = false}) =>
      _pick(account).albums(account, shared: shared);
  @override
  Future<List<CloudAlbumMember>> albumFiles(
    Account account,
    CloudAlbum album,
  ) => _pick(account).albumFiles(account, album);
  @override
  Future<List<List<String>>> incomingSharedFolders(Account account) =>
      _pick(account).incomingSharedFolders(account);
  @override
  Future<List<RecognizedPerson>?> people(
    Account account, {
    List<String> path = const [],
    bool optional = false,
  }) => _pick(account).people(account, path: path);
  @override
  Future<Uint8List> personPreview(Account account, RecognizedPerson person) =>
      _pick(account).personPreview(account, person);
  @override
  Future<PhotoLocation?> mapPosition(Account account) =>
      _pick(account).mapPosition(account);
  @override
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  }) => _pick(
    account,
  ).mapClusters(account, bounds: bounds, zoom: zoom, path: path);
  @override
  Future<TimelineResult?> timeline(Account account, TimelineQuery query) =>
      _pick(account).timeline(account, query);
  @override
  Future<({List<CloudFile> covers, List<PhotoFolder> children})> photoFolder(
    Account account,
    PhotoFolder folder, {
    bool includeChildrenWithMedia = false,
  }) => _pick(account).photoFolder(
    account,
    folder,
    includeChildrenWithMedia: includeChildrenWithMedia,
  );
  @override
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  }) => _pick(account).previews(account, files, size: size);
  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) => _pick(account).move(account, file, destination);
  @override
  Future<void> copy(
    Account account,
    CloudFile file,
    List<String> destination,
  ) => _pick(account).copy(account, file, destination);
  @override
  Future<void> delete(Account account, CloudFile file) =>
      _pick(account).delete(account, file);
  @override
  Future<void> createFolder(Account account, List<String> path) =>
      _pick(account).createFolder(account, path);
  @override
  Future<void> setFavorite(Account account, CloudFile file, bool value) =>
      _pick(account).setFavorite(account, file, value);
  @override
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  }) => _pick(account).uploadNew(
    account,
    path,
    bytes,
    size,
    sha1: sha1,
    modified: modified,
    replacing: replacing,
  );
  @override
  Future<RemoteStat?> stat(Account account, List<String> path) =>
      _pick(account).stat(account, path);
  @override
  Future<void> ensureFolder(Account account, List<String> path) =>
      _pick(account).ensureFolder(account, path);
  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) => _pick(
    account,
  ).download(account, file, expectedRevision: expectedRevision);
  @override
  Future<Uint8List> livePhotoVideo(Account account, CloudFile file) =>
      _pick(account).livePhotoVideo(account, file);
  @override
  Future<List<TrashEntry>> trash(Account account) =>
      _pick(account).trash(account);
  @override
  Future<void> restore(Account account, TrashEntry entry) =>
      _pick(account).restore(account, entry);
  @override
  Future<List<FileShare>> shares(Account account, CloudFile file) =>
      _pick(account).shares(account, file);
  @override
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  }) => _pick(
    account,
  ).createLink(account, file, password: password, expires: expires);
  @override
  Future<List<Sharee>> findSharees(
    Account account,
    String query, {
    required bool folder,
  }) => _pick(account).findSharees(account, query, folder: folder);
  @override
  Future<FileShare> shareWith(
    Account account,
    CloudFile file,
    Sharee sharee, {
    bool canEdit = false,
  }) => _pick(account).shareWith(account, file, sharee, canEdit: canEdit);
  @override
  Future<FileShare> setShareEditable(
    Account account,
    FileShare share,
    bool canEdit,
  ) => _pick(account).setShareEditable(account, share, canEdit);
  @override
  Future<void> revokeShare(Account account, FileShare share) =>
      _pick(account).revokeShare(account, share);
  @override
  Stream<Set<String>?> changes(Account account) =>
      _pick(account).changes(account);
}
