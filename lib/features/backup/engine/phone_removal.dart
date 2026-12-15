import 'dart:convert';

import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import '../platform/folder_access.dart';
import '../state/sync_journal.dart';
import 'fingerprint.dart';
import 'sync_engine.dart' show runConcurrently;

/// A phone album or folder that can be cleared, with what is in it.
class RemovalTarget {
  const RemovalTarget(this.name, this.path, this.files, this.bytes);

  final String name;

  /// Where it is under the backup's source: empty for the files at the top.
  final List<String> path;
  final int files;

  /// Total size, or 0 when the platform does not say.
  final int bytes;
}

/// Why a file stays on the phone.
enum KeepReason {
  /// The backup has no record of it, or it changed after it was backed up.
  notBackedUp,

  /// The server no longer has it, or has something else under that name.
  notOnServer,

  /// A server copy was listed, but its contents could not be verified.
  unverified,

  /// The receipt has a fingerprint and the server can serve a pinned revision.
  needsDownload,

  /// It belongs to a photo whose other parts could not be verified.
  partOfUnverified,
}

class KeptFile {
  const KeptFile(this.path, this.reason, [this.detail]);

  final List<String> path;
  final KeepReason reason;

  /// What exactly did not match, in words, for the screen.
  final String? detail;
}

/// One file that is safe to remove.
class RemovableFile {
  const RemovableFile(this.path, this.entry, this.receipt);

  final List<String> path;
  final DeviceEntry entry;
  final Receipt receipt;
}

/// What clearing one album or folder would do. Nothing is changed by making it.
class RemovalPlan {
  const RemovalPlan({
    required this.target,
    required this.removable,
    required this.kept,
  });

  final RemovalTarget target;

  /// Files that are on the server, unchanged, exactly as backed up.
  final List<RemovableFile> removable;
  final List<KeptFile> kept;

  int get bytes => removable.fold(
    0,
    (sum, f) => sum + (f.entry.size > 0 ? f.entry.size : f.receipt.size ?? 0),
  );

  int keptFor(KeepReason reason) =>
      kept.where((k) => k.reason == reason).length;

  bool get isEmpty => removable.isEmpty;

  /// Keep every component of a Live Photo together when filtering the plan.
  RemovalPlan filtered({
    DateTime? cutoff,
    bool keepFavorites = false,
    bool largeVideos = false,
  }) {
    bool excluded(RemovableFile f) =>
        (keepFavorites && f.entry.favorite != false) ||
        (largeVideos &&
            (!f.entry.contentType.startsWith('video/') ||
                (f.receipt.size ?? f.entry.size) < 100 * 1024 * 1024)) ||
        (cutoff != null &&
            (f.entry.modified <= 0 ||
                f.entry.modified >= cutoff.millisecondsSinceEpoch));
    final protected = {
      for (final file in removable)
        if (excluded(file) && file.entry.id != null) file.entry.id,
    };
    return RemovalPlan(
      target: target,
      kept: kept,
      removable: [
        for (final file in removable)
          if (!excluded(file) && !protected.contains(file.entry.id)) file,
      ],
    );
  }
}

/// A cache is local to one confirmed removal. A remote revision is still
/// checked for every batch, and a change forces a fresh full listing.
class RemovalListings {
  final _saved = <String, ({String revision, Map<String, RemoteStat> files})>{};
}

/// The outcome of removing, which may have stopped early.
class RemovalResult {
  const RemovalResult({
    required this.removed,
    required this.bytes,
    required this.stopped,
    this.reason,
    this.deviceDeclined = false,
  });

  final int removed;
  final int bytes;

  /// Whether it ended before everything planned was removed.
  final bool stopped;
  final String? reason;
  final bool deviceDeclined;
}

String _bare(String? etag) => (etag ?? '').replaceAll('"', '');

/// The albums or folders under [pair]'s source, each with its file count.
Future<List<RemovalTarget>> removalTargets(
  FolderAccess access,
  FolderPair pair,
) async {
  final token = pair.folder.token;
  final top = await access.list(token, const []);
  final targets = <RemovalTarget>[];
  Future<void> add(
    String name,
    List<String> path,
    List<DeviceEntry> items,
  ) async {
    final files = items.where((e) => !e.directory).toList();
    if (files.isEmpty) return;
    targets.add(
      RemovalTarget(
        name,
        path,
        files.length,
        files.fold(0, (sum, e) => sum + (e.size > 0 ? e.size : 0)),
      ),
    );
  }

  await runConcurrently(top.where((e) => e.directory).toList(), 4, (
    folder,
  ) async {
    await add(folder.name, [
      folder.name,
    ], await access.list(token, [folder.name]));
  });
  await add(pair.folder.name, const [], top);
  targets.sort((a, b) {
    if (a.bytes != b.bytes) return b.bytes.compareTo(a.bytes);
    if (a.files != b.files) return b.files.compareTo(a.files);
    return a.name.compareTo(b.name);
  });
  return targets;
}

/// Works out which files of [target] may be removed, by checking each against
/// the server now: the backup must have recorded the file as it is on the
/// phone, and the server must still hold what was uploaded. Nothing else is
/// ever offered. A photo made of several files is only removable when every one
/// of them is.
Future<RemovalPlan> planRemoval({
  bool verifyByDownload = false,
  required CloudBackend client,
  required FolderAccess access,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required RemovalTarget target,
  void Function(int checked, int total)? onProgress,
  bool Function()? cancelled,
}) async {
  final listed = await access.list(pair.folder.token, target.path);
  final files = [
    for (final entry in listed)
      if (!entry.directory) (path: [...target.path, entry.name], entry: entry),
  ];
  return verify(
    verifyByDownload: verifyByDownload,
    client: client,
    journal: journal,
    session: session,
    pair: pair,
    target: target,
    files: files,
    onProgress: onProgress,
    cancelled: cancelled,
  );
}

/// The checks of [planRemoval], applied to files already listed.
Future<RemovalPlan> verify({
  bool verifyByDownload = false,
  required CloudBackend client,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required RemovalTarget target,
  required List<({List<String> path, DeviceEntry entry})> files,
  void Function(int checked, int total)? onProgress,
  bool Function()? cancelled,
  RemovalListings? listings,
}) async {
  void check() {
    if (cancelled != null && cancelled()) {
      throw const FormatException('Check cancelled. No files removed.');
    }
  }

  check();
  onProgress?.call(0, files.length);
  final receipts = await journal.receiptsFor(pair.id, files.map((f) => f.path));
  final folders = <String, Future<Map<String, RemoteStat>>>{};
  Future<Map<String, RemoteStat>> listing(List<String> parent) async {
    final path = [...pair.cloudRoot, ...parent];
    final key = jsonEncode(path);
    try {
      if (client case final CloudChecksums checks) {
        final previous = listings?._saved[key];
        if (previous != null) {
          final revision = (await client.listFolder(
            session,
            path,
            metadataOnly: true,
            optional: true,
          )).revision;
          if (revision == previous.revision) return previous.files;
        }
        final result = await checks.checksumListing(session, path);
        final files = {
          for (final f in result.files)
            f.path.last: RemoteStat(
              isDirectory: false,
              size: f.size,
              etag: f.etag,
              sha1: f.sha1,
            ),
        };
        if (result.revision?.isNotEmpty == true) {
          listings?._saved[key] = (revision: result.revision!, files: files);
        }
        return files;
      }
      final result = await client.listFolder(session, path);
      return {
        for (final c in result.children)
          c.name: RemoteStat(
            isDirectory: c.isDirectory,
            size: c.size,
            etag: c.etag,
          ),
      };
    } on CloudException catch (error) {
      if (error.statusCode != 404) rethrow;
      return const {};
    }
  }

  final reasons = <String, KeepReason>{};
  final details = <String, String>{};
  final receiptOf = <String, Receipt>{};
  int done = 0;
  await runConcurrently(files, 4, (f) async {
    check();
    try {
      final key = jsonEncode(f.path);
      final receipt = receipts[key];
      if (receipt == null || receipt.version != f.entry.version) {
        reasons[key] = KeepReason.notBackedUp;
        details[key] = receipt == null
            ? 'the backup has no record of it'
            : 'it changed on the phone after it was backed up';
        return;
      }
      final parent = receipt.target.take(receipt.target.length - 1).toList();
      if (receipt.metadataOnly &&
          receipt.fingerprint == null &&
          !pair.trustNameSize) {
        reasons[key] = KeepReason.notBackedUp;
        details[key] = 'Run backup again to calculate the phone checksum.';
        return;
      }
      final folder = await folders.putIfAbsent(
        jsonEncode(parent),
        () => listing(parent),
      );
      final onServer = folder[receipt.target.last];
      final parts = receipt.targetVersion.split('|');
      final size = receipt.size ?? int.tryParse(parts.last);
      if (onServer == null ||
          onServer.isDirectory ||
          (size != null && onServer.size != size)) {
        reasons[key] = KeepReason.notOnServer;
        details[key] = onServer == null
            ? 'not found at /${[...pair.cloudRoot, ...receipt.target].join('/')}'
            : onServer.isDirectory
            ? 'a folder is there instead'
            : 'the size differs: backed up as $size bytes, the server has '
                  '${onServer.size}';
        return;
      }
      // The revision is the quick proof. A file that was moved, or touched by
      // the server, has a new one, so its checksum is compared instead: the same
      // checksum is the same file.
      // A name-matched revision is trusted only while the matching option is on.
      final trusted = !receipt.metadataOnly || pair.trustNameSize;
      final expected = trusted
          ? receipt.verifiedRevision ??
                (receipt.metadataOnly ? null : parts.first)
          : null;
      if (_bare(expected).isEmpty ||
          expected!.startsWith('W/') ||
          _bare(onServer.etag) != _bare(expected) ||
          (onServer.sha1 != null && onServer.sha1 != receipt.fingerprint)) {
        final problem = await _checksumProblem(
          client,
          session,
          pair,
          receipt,
          onServer,
          verifyByDownload: verifyByDownload,
          journal: journal,
          check: check,
        );
        if (problem != null) {
          final (reason, why) = problem;
          reasons[key] = reason;
          details[key] = pair.trustNameSize
              ? 'Content could not be confirmed: $why'
              : 'the server revision differs and $why';
          return;
        }
      }
      receiptOf[key] = receipt;
    } finally {
      done++;
      if (done == files.length || done % (verifyByDownload ? 5 : 100) == 0) {
        onProgress?.call(done, files.length);
        if (files.length > 400) await Future<void>.delayed(Duration.zero);
      }
    }
  });
  check();

  // Files that belong to one photo go together or not at all.
  final blocked = <String>{
    for (final f in files)
      if (f.entry.id != null && !receiptOf.containsKey(jsonEncode(f.path)))
        f.entry.id!,
  };
  final removable = <RemovableFile>[];
  final kept = <KeptFile>[];
  for (final f in files) {
    final key = jsonEncode(f.path);
    final receipt = receiptOf[key];
    if (receipt == null) {
      kept.add(KeptFile(f.path, reasons[key]!, details[key]));
    } else if (f.entry.id != null && blocked.contains(f.entry.id)) {
      kept.add(KeptFile(f.path, KeepReason.partOfUnverified));
    } else {
      removable.add(RemovableFile(f.path, f.entry, receipt));
    }
  }
  return RemovalPlan(target: target, removable: removable, kept: kept);
}

/// Null when the server's copy has the checksum recorded at upload; otherwise
/// why that could not be shown.
Future<(KeepReason, String)?> _checksumProblem(
  CloudBackend client,
  Account session,
  FolderPair pair,
  Receipt receipt,
  RemoteStat listed, {
  required bool verifyByDownload,
  required SyncJournal journal,
  required void Function() check,
}) async {
  final recorded = receipt.fingerprint;
  if (recorded == null) {
    return (KeepReason.unverified, 'no checksum was recorded at upload');
  }
  final path = [...pair.cloudRoot, ...receipt.target];
  final stat = listed.sha1 != null ? listed : await client.stat(session, path);
  if (stat == null || stat.isDirectory) {
    return (KeepReason.notOnServer, 'the file is no longer at that path');
  }
  if (stat.size != listed.size) {
    return (
      KeepReason.notOnServer,
      'the file size changed during verification',
    );
  }
  if (stat.sha1 == null) {
    final revision = stat.etag;
    if (revision == null ||
        _bare(revision).isEmpty ||
        revision.startsWith('W/')) {
      return (
        KeepReason.unverified,
        'no checksum or strong revision available',
      );
    }
    if ((!receipt.metadataOnly || pair.trustNameSize) &&
        _bare(receipt.verifiedRevision) == _bare(revision)) {
      return null;
    }
    if (!verifyByDownload) {
      return (
        KeepReason.needsDownload,
        'the server provided no SHA-1 checksum',
      );
    }
    check();
    final download = await client.download(
      session,
      CloudFile(
        path: path,
        name: path.last,
        isDirectory: false,
        size: stat.size,
      ),
      expectedRevision: revision,
    );
    var length = 0;
    final actual = await fingerprintOfStream(
      download.stream.timeout(const Duration(seconds: 45)).map((chunk) {
        check();
        length += chunk.length;
        return chunk;
      }),
    );
    if (length != stat.size || actual != recorded) {
      return (KeepReason.notOnServer, 'the downloaded content did not match');
    }
    check();
    await journal.rememberVerification(pair.id, receipt, revision);
    return null;
  }
  return stat.sha1 == recorded
      ? null
      : (KeepReason.notOnServer, 'its checksum is different');
}

/// Files per system confirmation. Small enough to read about, large enough
/// that a big album is not hundreds of prompts.
const removalBatch = 200;

/// Only actual uploads enter this queue. The caller holds the account run
/// lock, and the normal trash path checks the source and server again before
/// each native prompt. Never extend a selection to an older Live Photo part.
Future<RemovalResult> trashUploaded({
  required CloudBackend client,
  required FolderAccess access,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required bool Function() stopped,
}) async {
  if (!pair.removeAfterUpload ||
      pair.folder.kind == DeviceSourceKind.folder ||
      access is! RemovableAccess) {
    throw StateError('This backup cannot remove device originals.');
  }
  final folders = <String, List<Receipt>>{};
  for (final receipt in await journal.pendingCleanup(pair.id)) {
    final parent = receipt.path.take(receipt.path.length - 1).toList();
    folders.putIfAbsent(jsonEncode(parent), () => []).add(receipt);
  }
  int removed = 0, bytes = 0;
  RemovalResult result({bool halted = false, String? reason}) => RemovalResult(
    removed: removed,
    bytes: bytes,
    stopped: halted,
    reason: reason,
  );
  if (folders.isEmpty || stopped()) return result(halted: stopped());
  final token = pair.folder.token;
  final root = await access.list(token, const []);
  for (final group in folders.values) {
    if (stopped()) return result(halted: true);
    final parent = group.first.path.take(group.first.path.length - 1).toList();
    final local = parent.isEmpty ? root : await access.list(token, parent);
    final byName = {for (final r in group) r.path.last: r};
    bool eligible(DeviceEntry e) {
      final receipt = byName[e.name];
      return receipt != null &&
          receipt.version == e.version &&
          receipt.cleanupId == (e.id ?? '') &&
          receipt.fingerprint != null &&
          !receipt.metadataOnly;
    }

    final blocked = {
      for (final entry in local)
        if (entry.id != null && !eligible(entry)) entry.id,
    };
    final candidates = [
      for (final e in local)
        if (!e.directory && eligible(e) && !blocked.contains(e.id))
          (path: [...parent, e.name], entry: e),
    ];
    if (candidates.isEmpty) continue;
    final plan = await verify(
      client: client,
      journal: journal,
      session: session,
      pair: pair,
      target: RemovalTarget(pair.name, parent, candidates.length, 0),
      files: candidates,
      cancelled: stopped,
    );
    if (plan.isEmpty) continue;
    final outcome = await removeFromPhone(
      client: client,
      access: access,
      remover: access as RemovableAccess,
      journal: journal,
      session: session,
      pair: pair,
      plan: plan,
      shouldStop: stopped,
      afterUpload: true,
    );
    removed += outcome.removed;
    bytes += outcome.bytes;
    if (outcome.stopped) {
      return RemovalResult(
        removed: removed,
        bytes: bytes,
        stopped: true,
        reason: outcome.reason,
        deviceDeclined: outcome.deviceDeclined,
      );
    }
  }
  return result();
}

/// Moves the removable files of [plan] to the phone's trash, a batch at a time.
/// Each batch is checked against the server again just before the phone is
/// asked, so what was true at planning time is not taken on trust. It stops
/// when asked, when the user declines a prompt, or when a batch can no longer
/// be verified; what was already removed stays removed.
Future<RemovalResult> removeFromPhone({
  required CloudBackend client,
  required FolderAccess access,
  required RemovableAccess remover,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required RemovalPlan plan,
  bool afterUpload = false,
  void Function(int removed, int total)? onProgress,
  bool Function()? shouldStop,
}) async {
  // Group a Live Photo and its motion resource before dividing the work into
  // system prompts. Neither half can be approved in a different batch.
  final groups = <Object, List<RemovableFile>>{};
  for (final f in plan.removable) {
    groups.putIfAbsent(f.entry.id ?? f, () => []).add(f);
  }
  final batches = <List<RemovableFile>>[];
  for (final group in groups.values) {
    if (batches.isEmpty || batches.last.length + group.length > removalBatch) {
      batches.add([]);
    }
    batches.last.addAll(group);
  }
  final all = plan.removable;
  final listings = RemovalListings();
  var removed = 0;
  var bytes = 0;
  onProgress?.call(0, all.length);
  for (final batch in batches) {
    if (shouldStop?.call() ?? false) {
      return RemovalResult(
        removed: removed,
        bytes: bytes,
        stopped: true,
        reason: 'Stopped. What was removed stays removed.',
      );
    }
    // Look again: the phone and the server may both have changed.
    if (afterUpload && plan.target.path.isNotEmpty) {
      // Native photo sources rebuild their album tree at the root.
      await access.list(pair.folder.token, const []);
    }
    final fresh = await access.list(pair.folder.token, plan.target.path);
    final byName = {for (final e in fresh) e.name: e};
    final ids = {
      for (final f in batch)
        if (f.entry.id != null) f.entry.id,
    };
    final names = {for (final f in batch) f.path.last};
    final extraPart = fresh.any(
      (e) => ids.contains(e.id) && !names.contains(e.name),
    );
    final again = <({List<String> path, DeviceEntry entry})>[];
    for (final f in batch) {
      final entry = byName[f.path.last];
      if (entry != null &&
          entry.version == f.entry.version &&
          entry.favorite == f.entry.favorite &&
          entry.id == f.entry.id) {
        again.add((path: f.path, entry: entry));
      }
    }
    final checked = await verify(
      client: client,
      journal: journal,
      session: session,
      pair: pair,
      target: plan.target,
      files: again,
      listings: listings,
    );
    if (extraPart || checked.removable.length != batch.length) {
      return RemovalResult(
        removed: removed,
        bytes: bytes,
        stopped: true,
        reason:
            'Some files changed since the check, so nothing more was removed. '
            'Check again.',
      );
    }
    if (shouldStop?.call() ?? false) {
      return RemovalResult(
        removed: removed,
        bytes: bytes,
        stopped: true,
        reason: 'Stopped before the next confirmation.',
      );
    }
    final gone = await remover.moveToTrash(pair.folder.token, [
      for (final f in checked.removable) (path: f.path, entry: f.entry),
    ]);
    if (afterUpload) await journal.finishCleanup(pair.id, paths: gone);
    removed += gone.length;
    for (final f in checked.removable) {
      if (gone.any((p) => jsonEncode(p) == jsonEncode(f.path))) {
        bytes += f.entry.size > 0 ? f.entry.size : f.receipt.size ?? 0;
      }
    }
    onProgress?.call(removed, all.length);
    if (gone.length != batch.length) {
      return RemovalResult(
        removed: removed,
        bytes: bytes,
        stopped: true,
        reason: 'Stopped: the phone did not remove the last batch.',
        deviceDeclined: true,
      );
    }
  }
  return RemovalResult(removed: removed, bytes: bytes, stopped: false);
}
