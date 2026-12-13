import 'dart:convert';

import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import '../platform/folder_access.dart';
import '../state/sync_journal.dart';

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

/// The outcome of removing, which may have stopped early.
class RemovalResult {
  const RemovalResult({
    required this.removed,
    required this.bytes,
    required this.stopped,
    this.reason,
  });

  final int removed;
  final int bytes;

  /// Whether it ended before everything planned was removed.
  final bool stopped;
  final String? reason;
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

  for (final folder in top.where((e) => e.directory)) {
    await add(folder.name, [
      folder.name,
    ], await access.list(token, [folder.name]));
  }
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
  required CloudBackend client,
  required FolderAccess access,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required RemovalTarget target,
}) async {
  final listed = await access.list(pair.folder.token, target.path);
  final files = [
    for (final entry in listed)
      if (!entry.directory) (path: [...target.path, entry.name], entry: entry),
  ];
  return verify(
    client: client,
    journal: journal,
    session: session,
    pair: pair,
    target: target,
    files: files,
  );
}

/// The checks of [planRemoval], applied to files already listed.
Future<RemovalPlan> verify({
  required CloudBackend client,
  required SyncJournal journal,
  required Account session,
  required FolderPair pair,
  required RemovalTarget target,
  required List<({List<String> path, DeviceEntry entry})> files,
}) async {
  final receipts = <String, Receipt>{};
  for (var i = 0; i < files.length; i += 400) {
    receipts.addAll(
      await journal.receiptsFor(pair.id, [
        for (final f in files.skip(i).take(400)) f.path,
      ]),
    );
  }
  final folders = <String, Map<String, CloudFile>>{};
  Future<Map<String, CloudFile>> folder(List<String> parent) async {
    final key = jsonEncode(parent);
    final known = folders[key];
    if (known != null) return known;
    try {
      final listing = await client.listFolder(session, [
        ...pair.cloudRoot,
        ...parent,
      ]);
      return folders[key] = {for (final c in listing.children) c.name: c};
    } on CloudException catch (error) {
      if (error.statusCode != 404) rethrow;
      return folders[key] = const {};
    }
  }

  final reasons = <String, KeepReason>{};
  final details = <String, String>{};
  final receiptOf = <String, Receipt>{};
  for (final f in files) {
    final key = jsonEncode(f.path);
    final receipt = receipts[key];
    if (receipt == null || receipt.version != f.entry.version) {
      reasons[key] = KeepReason.notBackedUp;
      details[key] = receipt == null
          ? 'the backup has no record of it'
          : 'it changed on the phone after it was backed up';
      continue;
    }
    final parent = receipt.target.take(receipt.target.length - 1).toList();
    if (receipt.targetVersion.startsWith('metadata:')) {
      reasons[key] = KeepReason.notBackedUp;
      details[key] =
          'Only metadata matched. Turn off matching by name, size and date and run backup to verify content.';
      continue;
    }
    final onServer = (await folder(parent))[receipt.target.last];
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
      continue;
    }
    // The revision is the quick proof. A file that was moved, or touched by
    // the server, has a new one, so its checksum is compared instead: the same
    // checksum is the same file.
    if (pair.trustNameSize ||
        _bare(parts.first).isEmpty ||
        _bare(onServer.etag) != _bare(parts.first)) {
      final why = await _checksumProblem(client, session, pair, receipt);
      if (why != null) {
        reasons[key] = KeepReason.notOnServer;
        details[key] = pair.trustNameSize
            ? 'Content could not be confirmed: $why'
            : 'the server revision differs and $why';
        continue;
      }
    }
    receiptOf[key] = receipt;
  }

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
Future<String?> _checksumProblem(
  CloudBackend client,
  Account session,
  FolderPair pair,
  Receipt receipt,
) async {
  final recorded = receipt.fingerprint;
  if (recorded == null) return 'no checksum was recorded when it was uploaded';
  final stat = await client.stat(session, [
    ...pair.cloudRoot,
    ...receipt.target,
  ]);
  if (stat == null || stat.isDirectory) return 'the server could not be read';
  if (stat.sha1 == null) return 'the server holds no checksum to compare';
  return stat.sha1 == recorded ? null : 'its checksum is different';
}

/// Files per system confirmation. Small enough to read about, large enough
/// that a big album is not hundreds of prompts.
const removalBatch = 200;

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
      );
    }
  }
  return RemovalResult(removed: removed, bytes: bytes, stopped: false);
}
