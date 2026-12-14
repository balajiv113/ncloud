import 'dart:typed_data';

import '../../discovery_models.dart';
import '../../models.dart';

class CloudException implements Exception {
  const CloudException(this.message, {this.statusCode, this.retryable = false});
  final String message;
  final int? statusCode;
  final bool retryable;

  @override
  String toString() => message;
}

/// Browser authorization URL; adapter-specific polling state stays private.
abstract interface class LoginFlow {
  Uri get login;
}

typedef PlaybackSource = ({Uri uri, Map<String, String> headers});

typedef SsoProvider = ({String id, String name});
typedef OpenAuthBrowser =
    Future<Uri?> Function(Uri login, String callbackScheme);

/// Public sign-in options discovered on the selected server, before any
/// user credentials are submitted. A web-only provider cannot return to us.
class SignInOptions {
  const SignInOptions({this.providers = const [], this.webOnly = false});
  final List<SsoProvider> providers;
  final bool webOnly;
}

abstract interface class ServerSignIn {
  Future<SignInOptions> signInOptions(Uri server);
  Future<Account?> signInWithSso(
    Uri server,
    SsoProvider provider,
    OpenAuthBrowser open,
    bool Function() current,
  );
}

/// What the server reports after storing an upload.
class UploadResult {
  const UploadResult({this.etag, this.fileId});

  /// The new file's revision, as the server states it.
  final String? etag;
  final String? fileId;
}

/// One item as the server holds it.
class RemoteStat {
  const RemoteStat({
    required this.isDirectory,
    this.size = 0,
    this.etag,
    this.sha1,
  });

  final bool isDirectory;
  final int size;
  final String? etag;

  /// The fingerprint stored with the file, lower case hex, when it has one.
  final String? sha1;
}

class CloudDownload {
  const CloudDownload(this.file, this.stream);

  /// Metadata of the downloaded file, including its account-relative path.
  final CloudFile file;
  final Stream<List<int>> stream;
}

class FolderListing {
  const FolderListing({this.self, this.children = const [], this.revision});

  final CloudFile? self;
  final List<CloudFile> children;
  final String? revision;
}

/// Sparse provider metadata for an album member. Missing fields are unknown,
/// rather than zero, false or empty, and can be reconciled with cached files.
class CloudAlbumMember {
  const CloudAlbumMember({
    required this.reference,
    this.id,
    this.originalName,
    this.displayName,
    this.contentType,
    this.size,
    this.modified,
    this.revision,
    this.favorite,
  });

  final List<String> reference;
  final String? id;
  final String? originalName;
  final String? displayName;
  final String? contentType;
  final int? size;
  final DateTime? modified;
  final String? revision;
  final bool? favorite;
}

/// A timeline request. A null [dayIds] requests the day index; otherwise only
/// the specified days are loaded. Use [TimelineQuery.page] for unindexed
/// browsing. [optional] applies to index requests; [resolvePaths] applies to
/// indexed items.
class TimelineQuery {
  const TimelineQuery({
    this.dayIds,
    this.path = const [],
    this.recursive = true,
    this.favorites = false,
    this.optional = false,
    this.resolvePaths = true,
    this.person,
    this.mapBounds,
  }) : paged = false,
       cursor = null,
       limit = 200;

  const TimelineQuery.page({
    this.path = const [],
    this.recursive = true,
    this.favorites = false,
    this.cursor,
    this.limit = 200,
  }) : dayIds = null,
       optional = false,
       resolvePaths = true,
       person = null,
       mapBounds = null,
       paged = true;

  final List<int>? dayIds;
  final List<String> path;
  final bool recursive;
  final bool favorites;
  final bool optional;
  final bool resolvePaths;
  final RecognizedPerson? person;

  /// Null means no geographic filter; an empty list is invalid.
  final List<PhotoMapBounds>? mapBounds;
  final bool paged;
  final String? cursor;
  final int limit;
}

class TimelineResult {
  const TimelineResult.index(List<TimelineDay> this.days)
    : items = null,
      nextCursor = null;
  const TimelineResult.items(List<CloudFile> this.items)
    : days = null,
      nextCursor = null;
  const TimelineResult.page(List<CloudFile> this.items, this.nextCursor)
    : days = null;

  /// Only the field corresponding to the request is populated.
  final List<TimelineDay>? days;
  final List<CloudFile>? items;

  /// Opaque page continuation, scoped to the same account and query.
  final String? nextCursor;
}

/// Server operations used by browsing, discovery, transfers and folder sync.
///
/// Paths are account-relative names; album references are opaque to consumers.
/// Optional discovery returns null only when unsupported, never on auth or
/// connection failure. Implementations retain their own protocol fallbacks.
/// A server that takes a large file in pieces and carries on where an
/// interrupted upload stopped, instead of starting again.
abstract interface class ResumableUploads {
  /// Creates a new file like [CloudBackend.uploadNew], fails with status 412 if
  /// the destination exists, and sends the file in pieces. [read] gives the
  /// bytes from `start` up to, not including, `end`. Pieces that reached the
  /// server in an earlier try are not sent again. [onProgress] is told how many
  /// bytes of the file are on the server so far.
  Future<UploadResult> uploadResumable(
    Account account,
    List<String> path,
    Stream<List<int>> Function(int start, int end) read,
    int size, {
    required String sha1,
    DateTime? modified,
    void Function(int sent)? onProgress,
  });
}

/// What a provider can do. The app shows a screen or action only when the
/// active source supports it, so a photos-only provider has no Drive.
class CloudCapabilities {
  const CloudCapabilities({
    this.files = false,
    this.photos = false,
    this.albums = false,
    this.sharing = false,
    this.trash = false,
    this.search = false,
    this.people = false,
    this.map = false,
    this.deleteFiles = false,
  });

  /// Every capability; what the app assumed before providers were pluggable.
  static const all = CloudCapabilities(
    files: true,
    photos: true,
    albums: true,
    sharing: true,
    trash: true,
    search: true,
    people: true,
    map: true,
    deleteFiles: true,
  );

  /// Browsing folders and uploading files (Drive).
  final bool files;

  /// A photo timeline and photo previews.
  final bool photos;
  final bool albums;
  final bool sharing;
  final bool trash;
  final bool search;
  final bool people;
  final bool map;
  final bool deleteFiles;
}

/// Implemented by backends that report what they support. A backend without it
/// is treated as supporting everything, which is how the Nextcloud-only app
/// behaved before.
abstract interface class CloudDescribed {
  CloudCapabilities get capabilities;
}

CloudCapabilities capabilitiesOf(CloudBackend backend) =>
    backend is CloudDescribed
    ? (backend as CloudDescribed).capabilities
    : CloudCapabilities.all;

/// A search over the whole library on the server, by name and date.
class CloudSearchQuery {
  const CloudSearchQuery({
    required this.text,
    this.from,
    this.to,
    this.limit = 200,
  });

  /// Matched against file names, case-insensitively, anywhere in the library.
  final String text;

  /// Only files modified at or after [from], when set.
  final DateTime? from;

  /// Only files modified before [to], when set.
  final DateTime? to;
  final int limit;
}

/// Implemented by backends that can search the whole library. Callers check for
/// it, so a backend without search still works.
abstract interface class CloudSearch {
  Future<List<CloudFile>> search(Account account, CloudSearchQuery query);
}

/// A file on the server and the SHA-1 the server stores for it, when it has one.
class RemoteChecksum {
  const RemoteChecksum(
    this.path,
    this.sha1, {
    this.size = -1,
    this.modified,
    this.etag,
  });

  final List<String> path;
  final String? sha1;

  /// The file's revision from the same listing, not the folder's revision.
  final String? etag;

  /// The file's size in bytes, or -1 when the listing did not report it.
  final int size;

  /// When the server last changed the file, or null when it did not say.
  final DateTime? modified;
}

/// What a folder holds, read from metadata only: its own revision, the files
/// directly in it with their stored SHA-1s, and the folders directly in it.
class ChecksumListing {
  const ChecksumListing({
    required this.revision,
    required this.files,
    required this.folders,
  });

  final String? revision;
  final List<RemoteChecksum> files;
  final List<List<String>> folders;
}

/// Lists a folder's stored checksums without downloading any file. Providers
/// that can do this implement it; the rest are left out of the index.
abstract interface class CloudChecksums {
  Future<ChecksumListing> checksumListing(Account account, List<String> path);
}

/// An authenticated storage check. Servers with unlimited or undisclosed
/// quotas may still report usage without a limit.
typedef StorageUsage = ({int? used, int? total});

abstract interface class CloudStorageInfo {
  Future<StorageUsage> storageUsage(Account account);
}

/// Album membership references existing originals on the server.
abstract interface class CloudAlbumWriter {
  Future<CloudAlbum> createAlbum(Account account, String name);
  Future<void> addToAlbum(Account account, CloudAlbum album, CloudFile file);
}

/// A media library ingests originals by content rather than exposing a DAV
/// directory tree. Its acknowledgements never authorize local deletion.
abstract interface class MediaLibraryProvider {
  String get serviceName;
  Future<void> signOut(Account account);
  Future<({String id, bool duplicate})> importMedia(
    Account account,
    String filename,
    int size,
    Stream<List<int>> Function() open, {
    required void Function(int) progress,
    required void Function() check,
  });
}

abstract interface class CloudBackend {
  void close();

  /// Decode a session written by this provider; reject other providers.
  Account restoreAccount(String value);
  Future<LoginFlow> startLogin(Uri server);
  Future<Account?> pollLogin(Uri server, LoginFlow flow);
  Future<Account> authenticate(
    Uri server,
    String loginName,
    String appPassword,
  );

  /// A seekable authenticated stream. Providers accept pathless timeline items.
  Future<PlaybackSource> playbackSource(Account account, CloudFile file);

  /// Metadata-only inspection need not enumerate children. With [optional],
  /// an unsupported inspection returns a null revision; failures still throw.
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  });

  Future<Map<String, CloudFile>> resolveFileIds(
    Account account,
    List<String> ids,
  );

  Future<List<CloudAlbum>> albums(Account account, {bool shared = false});
  Future<List<CloudAlbumMember>> albumFiles(Account account, CloudAlbum album);
  Future<List<List<String>>> incomingSharedFolders(Account account);
  Future<List<RecognizedPerson>?> people(
    Account account, {
    List<String> path = const [],
    bool optional = false,
  });
  Future<Uint8List> personPreview(Account account, RecognizedPerson person);
  Future<PhotoLocation?> mapPosition(Account account);
  Future<List<PhotoMapCluster>> mapClusters(
    Account account, {
    required PhotoMapBounds bounds,
    required int zoom,
    List<String> path = const [],
  });

  /// Null means the optional indexed timeline is unsupported. Empty results
  /// are successful responses; other failures must be surfaced. Page cursors
  /// are valid only for the same account and query.
  Future<TimelineResult?> timeline(Account account, TimelineQuery query);

  /// Inspects an indexed folder for direct media and descendant candidates.
  /// [includeChildrenWithMedia] keeps walking the source root even if it has
  /// loose photos; returned children contain media in their subtrees.
  Future<({List<CloudFile> covers, List<PhotoFolder> children})> photoFolder(
    Account account,
    PhotoFolder folder, {
    bool includeChildrenWithMedia = false,
  });

  /// Results correspond positionally to the requested files. Null entries may
  /// be retried singly; request failures must throw rather than appear empty.
  Future<List<Uint8List?>> previews(
    Account account,
    List<CloudFile> files, {
    int size = 384,
  });
  Future<void> move(Account account, CloudFile file, List<String> destination);
  Future<void> copy(Account account, CloudFile file, List<String> destination);
  Future<void> delete(Account account, CloudFile file);
  Future<void> createFolder(Account account, List<String> path);
  Future<void> setFavorite(Account account, CloudFile file, bool value);

  /// Atomically creates a new file and fails with status 412 if the destination
  /// exists. A [sha1] fingerprint lets the server verify what it received and
  /// keep it; [modified] becomes the file's modification time. With
  /// [replacing], the file must already exist with that revision and is
  /// replaced by a new version of it; a different revision fails with 412.
  Future<UploadResult> uploadNew(
    Account account,
    List<String> path,
    Stream<List<int>> bytes,
    int size, {
    String? sha1,
    DateTime? modified,
    String? replacing,
  });

  /// Size, revision and fingerprint of one file or folder, or null if it does
  /// not exist. One small request, whatever the size of the folder around it.
  Future<RemoteStat?> stat(Account account, List<String> path);

  /// Creates a folder unless it already exists.
  Future<void> ensureFolder(Account account, List<String> path);

  /// Accepts pathless items. If [expectedRevision] is supplied, fails unless
  /// that revision is read and returns it in the downloaded file's metadata.
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  });

  /// The short video of a Live Photo ([CloudFile.isLive]) as MP4 or MOV bytes.
  Future<Uint8List> livePhotoVideo(Account account, CloudFile file);
  Future<List<TrashEntry>> trash(Account account);
  Future<void> restore(Account account, TrashEntry entry);

  /// Every way [file] is shared by this account: links, people and groups.
  Future<List<FileShare>> shares(Account account, CloudFile file);

  /// Creates a read-only public link.
  Future<FileShare> createLink(
    Account account,
    CloudFile file, {
    String? password,
    DateTime? expires,
  });

  /// People and groups matching [query] that [file] can be shared with.
  Future<List<Sharee>> findSharees(
    Account account,
    String query, {
    required bool folder,
  });

  /// Gives [sharee] access to [file], read-only unless [canEdit].
  Future<FileShare> shareWith(
    Account account,
    CloudFile file,
    Sharee sharee, {
    bool canEdit = false,
  });

  /// Changes what a person or group share allows.
  Future<FileShare> setShareEditable(
    Account account,
    FileShare share,
    bool canEdit,
  );

  Future<void> revokeShare(Account account, FileShare share);

  /// Optional server hints. Polling remains active when the stream is empty.
  /// A null event invalidates the scope; a set identifies changed file IDs.
  Stream<Set<String>?> changes(Account account);
}
