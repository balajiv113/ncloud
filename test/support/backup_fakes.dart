import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/platform/folder_access.dart';
import 'package:ncloud/models.dart';

/// A server that counts the work it is asked to do, and can be told to fail in
/// specific ways, so tests can check cost and error handling.
class FakeServer implements CloudBackend, ResumableUploads, CloudChecksums {
  FakeServer() {
    folders.addAll(['', 'Backup']);
  }

  final folders = <String>{};
  final files =
      <String, ({List<int> bytes, int size, String etag, String? sha1})>{};

  /// Behave like a server that does not keep a checksum with the file.
  bool dropFingerprints = false;

  int listings = 0;
  int checksumListings = 0;
  bool omitListingRevisions = false;
  Future<void> Function()? beforeDownload;
  int entriesListed = 0;
  int stats = 0;
  int uploads = 0;
  int folderRequests = 0;
  final uploadLog = <({List<String> path, String? sha1, DateTime? modified})>[];

  /// When each file was last changed, for the files a test gives one.
  final modifiedAt = <String, DateTime>{};

  /// Runs before each upload; throw to make the server fail it.
  FutureOr<void> Function(List<String> path, int attempt)? beforeUpload;
  final _attempts = <String, int>{};
  int _revision = 0;

  @override
  Future<ChecksumListing> checksumListing(
    Account account,
    List<String> path,
  ) async {
    checksumListings++;
    final prefix = path.isEmpty ? '' : '${path.join('/')}/';
    return ChecksumListing(
      revision: 'rev',
      files: [
        for (final entry in files.entries)
          if (entry.key.startsWith(prefix) &&
              !entry.key.substring(prefix.length).contains('/'))
            RemoteChecksum(
              entry.key.split('/'),
              entry.value.sha1,
              etag: omitListingRevisions ? null : entry.value.etag,
              size: entry.value.size,
              modified: modifiedAt[entry.key],
            ),
      ],
      folders: const [],
    );
  }

  void put(String path, List<int> bytes, {String? sha1, DateTime? modified}) {
    final parts = path.split('/');
    for (var i = 1; i < parts.length; i++) {
      folders.add(parts.take(i).join('/'));
    }
    files[path] = (
      bytes: bytes,
      size: bytes.length,
      etag: '"${++_revision}"',
      sha1: sha1,
    );
    if (modified != null) modifiedAt[path] = modified;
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
    final name = path.join('/');
    final attempt = _attempts[name] = (_attempts[name] ?? 0) + 1;
    await beforeUpload?.call(path, attempt);
    if (replacing == null
        ? files.containsKey(name)
        : files[name]?.etag != replacing) {
      throw const CloudException('exists', statusCode: 412);
    }
    final data = await bytes.expand((chunk) => chunk).toList();
    if (sha1 != null && sha1 != sha1Of(data)) {
      throw const CloudException('checksum mismatch', statusCode: 400);
    }
    put(name, data, sha1: dropFingerprints ? null : sha1, modified: modified);
    uploads++;
    uploadLog.add((path: path, sha1: sha1, modified: modified));
    return UploadResult(etag: files[name]!.etag);
  }

  /// Pieces of resumable uploads that reached the server and were not joined
  /// yet, by destination, so a later try can carry on.
  final Map<String, Set<int>> pieces = {};
  int pieceSize = 10;
  int piecesSent = 0;

  /// Runs before each piece is taken; throw to drop the connection there.
  FutureOr<void> Function(List<String> path, int piece, int attempt)?
  beforePiece;
  final _pieceAttempts = <String, int>{};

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
    final name = path.join('/');
    final attempt = _pieceAttempts[name] = (_pieceAttempts[name] ?? 0) + 1;
    final done = pieces.putIfAbsent(name, () => {});
    final count = (size + pieceSize - 1) ~/ pieceSize;
    for (var i = 0; i < count; i++) {
      final end = (i + 1) * pieceSize > size ? size : (i + 1) * pieceSize;
      if (done.contains(i)) {
        onProgress?.call(end);
        continue;
      }
      await beforePiece?.call(path, i, attempt);
      await read(i * pieceSize, end).expand((c) => c).toList();
      done.add(i);
      piecesSent++;
      onProgress?.call(end);
    }
    if (files.containsKey(name)) {
      pieces.remove(name);
      throw const CloudException('exists', statusCode: 412);
    }
    final data = await read(0, size).expand((chunk) => chunk).toList();
    if (sha1 != sha1Of(data)) {
      throw const CloudException('checksum mismatch', statusCode: 400);
    }
    put(name, data, sha1: dropFingerprints ? null : sha1, modified: modified);
    pieces.remove(name);
    uploads++;
    uploadLog.add((path: path, sha1: sha1, modified: modified));
    return UploadResult(etag: files[name]!.etag);
  }

  int downloads = 0;

  @override
  Future<CloudDownload> download(
    Account account,
    CloudFile file, {
    String? expectedRevision,
  }) async {
    downloads++;
    await beforeDownload?.call();
    final value = files[file.path.join('/')];
    if (value == null) throw const CloudException('gone', statusCode: 404);
    return CloudDownload(file, Stream.value(value.bytes));
  }

  int moves = 0;

  @override
  Future<void> move(
    Account account,
    CloudFile file,
    List<String> destination,
  ) async {
    final from = file.path.join('/');
    final to = destination.join('/');
    if (files.containsKey(to)) {
      throw const CloudException('exists', statusCode: 412);
    }
    final value = files.remove(from);
    if (value == null) throw const CloudException('gone', statusCode: 404);
    // A real server gives a moved file a new revision.
    files[to] = (
      bytes: value.bytes,
      size: value.size,
      etag: '"${++_revision}"',
      sha1: value.sha1,
    );
    moves++;
  }

  @override
  Future<RemoteStat?> stat(Account account, List<String> path) async {
    stats++;
    final name = path.join('/');
    if (folders.contains(name)) return const RemoteStat(isDirectory: true);
    final file = files[name];
    return file == null
        ? null
        : RemoteStat(
            isDirectory: false,
            size: file.size,
            etag: file.etag,
            sha1: file.sha1,
          );
  }

  @override
  Future<void> ensureFolder(Account account, List<String> path) async {
    folderRequests++;
    folders.add(path.join('/'));
  }

  @override
  Future<FolderListing> listFolder(
    Account account,
    List<String> path, {
    bool metadataOnly = false,
    bool optional = false,
  }) async {
    listings++;
    final prefix = path.isEmpty ? '' : '${path.join('/')}/';
    final children = [
      for (final name in files.keys)
        if (name.startsWith(prefix) &&
            !name.substring(prefix.length).contains('/'))
          CloudFile(
            path: name.split('/'),
            name: name.split('/').last,
            isDirectory: false,
            size: files[name]!.size,
            etag: files[name]!.etag,
          ),
    ];
    entriesListed += children.length;
    return FolderListing(children: children);
  }

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'Unexpected backend call: ${invocation.memberName}',
  );
}

String sha1Of(List<int> data) => sha1.convert(data).toString();

/// A device folder of generated files, listed and exported like a real one.
class FakeDevice implements FolderAccess {
  FakeDevice(this.staging);

  final Directory staging;
  final entries = <String, DeviceEntry>{};
  final contents = <String, List<int>>{};
  bool wifi = true;
  int exports = 0;
  int discards = 0;

  /// Runs before each export; throw to make the provider fail that file.
  FutureOr<void> Function(String name)? beforeExport;

  void add(
    String path,
    List<int> bytes, {
    int modified = 1700000000000,
    String? id,
  }) {
    final name = path.split('/').last;
    entries[path] = DeviceEntry(
      name,
      false,
      bytes.length,
      modified,
      contentType: 'image/jpeg',
      id: id,
    );
    contents[path] = bytes;
  }

  /// What is directly in [path]: the files there and the folders below it.
  /// Files are added with their whole path, such as `Trips/Rome/a.jpg`.
  @override
  Future<List<DeviceEntry>> list(String token, List<String> path) async {
    final prefix = path.isEmpty ? '' : '${path.join('/')}/';
    final result = <DeviceEntry>[];
    final folders = <String>{};
    for (final MapEntry(key: name, value: entry) in entries.entries) {
      if (!name.startsWith(prefix)) continue;
      final rest = name.substring(prefix.length);
      final slash = rest.indexOf('/');
      if (slash < 0) {
        result.add(entry);
      } else {
        folders.add(rest.substring(0, slash));
      }
    }
    return [
      for (final folder in folders) DeviceEntry(folder, true, 0, 0),
      ...result,
    ];
  }

  @override
  Future<File> export(
    String token,
    List<String> path,
    DeviceEntry expected,
  ) async {
    exports++;
    await beforeExport?.call(path.last);
    final file = File('${staging.path}/${exports}_${path.last}.part');
    await file.writeAsBytes(contents[path.join('/')]!);
    return file;
  }

  @override
  Future<void> discard(File staged) async {
    discards++;
    if (await staged.exists()) await staged.delete();
  }

  @override
  Future<SyncConditions> conditions() async =>
      SyncConditions(wifi: wifi, charging: true);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'Unexpected device call: ${invocation.memberName}',
  );
}

/// A device that can also move files to the phone's trash, asking first.
class RemovableDevice extends FakeDevice implements RemovableAccess {
  RemovableDevice(super.staging);

  /// How many system prompts were shown, and the size of each batch.
  final prompts = <int>[];

  /// The prompt after which the user says no, counting from 1.
  int? declineAt;

  /// Runs before a prompt, to change things behind the app's back.
  void Function(int prompt)? beforePrompt;

  @override
  Future<List<List<String>>> moveToTrash(
    String token,
    List<RemovalFile> files,
  ) async {
    prompts.add(files.length);
    beforePrompt?.call(prompts.length);
    if (declineAt == prompts.length) return const [];
    final removed = <List<String>>[];
    for (final f in files) {
      if (entries.remove(f.path.join('/')) != null) {
        contents.remove(f.path.join('/'));
        removed.add(f.path);
      }
    }
    return removed;
  }
}
