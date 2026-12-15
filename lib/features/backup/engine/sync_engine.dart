import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import '../archive/takeout_archive.dart';
import '../platform/folder_access.dart';
import '../state/sync_journal.dart';
import 'adaptive_limit.dart';
import '../model/backup_state.dart';
import 'backup_preview.dart';
import 'file_mark.dart';
import 'conflict_name.dart';
import 'failure_policy.dart';
import 'fingerprint.dart';
import 'pair_policy.dart';
import 'sync_progress.dart';

export 'sync_progress.dart';

/// Thrown by a stop check when the run should end early, such as when the user
/// pauses or the app leaves the foreground.
class SyncStopped implements Exception {}

class WifiUnavailable extends FormatException {
  const WifiUnavailable()
    : super('Waiting for Wi-Fi. Backup will retry when the app is open.');
}

/// The most device files one pair may hold. It bounds memory, not time.
const _maxEntries = 300000;
const _maxDepth = 64;

/// A file that keeps failing is left alone after this many runs, until the
/// user retries or the file changes.
const _maxAttempts = 5;

FormatException _tooLarge() => const FormatException(
  'This pair holds more files than can be backed up as one. '
  'Choose a smaller folder.',
);

/// The revision of a server file, which a receipt records after an upload.
/// A server that supplies none cannot be backed up to safely.
String remoteVersion(CloudFile file) {
  if (file.etag?.isNotEmpty != true) {
    throw const FormatException(
      'The server did not supply a file revision. Sync stopped safely.',
    );
  }
  return '${file.etag}|${file.size}';
}

/// A file on the device that the pair's rules allow.
class _Item {
  _Item(this.path, this.entry);

  final List<String> path;
  final DeviceEntry entry;

  /// The path as one string, to look the file up by.
  late final String key = _pathKey(path);

  /// What an earlier run recorded for this path when its version has since
  /// changed: the same file touched or edited, not a new one.
  Receipt? previous;

  /// Whether an earlier run recorded a failure for it, to be cleared on success.
  bool hadFailure = false;

  /// Whether the cloud was checked for this file before its upload, so the
  /// upload does not check it again.
  String? checkedFingerprint;

  /// What the file holds while it is tried, and kept across retries: its row on
  /// the card, the temporary copy and its fingerprint, and the copy space
  /// reserved for it. They are given back when the file is finished with.
  ActiveFile? active;
  File? staged;
  String? fingerprint;
  int? reserved;
  _Lane? lane;
}

/// The places one kind of file works through: copying, holding its copy, and
/// uploading.
class _Lane {
  _Lane({required this.copies, required this.held, required this.uploads});

  final Places copies;
  final Reservation held;
  final Places uploads;
}

/// The key the journal stores a path under.
/// What a run has to do: the files to upload, and how many needed nothing.
class _Plan {
  _Plan(this.todo, this.backedUp, this.blocked);

  /// Files to upload this run.
  final List<_Item> todo;

  /// Files whose current version is already on the server.
  final List<_Item> backedUp;

  /// Files skipped because they have failed in several runs.
  final List<_Item> blocked;

  int get alreadyBackedUp => backedUp.length;
}

String _pathKey(List<String> path) => jsonEncode(path);

/// Uploads the files of one device folder that the server does not have yet.
///
/// Nothing is ever deleted or overwritten. An upload creates a new file, and a
/// destination that already exists gets a renamed copy. The one change to what
/// the server already holds is a move: when a file moved on the device, the
/// server copy it was uploaded as is moved to match. A receipt is written only
/// after the server confirmed an upload, so an interrupted run resumes where it
/// stopped.
///
/// It is built to stay cheap with a very large library. The server is never
/// asked to list a folder to confirm an upload, receipts are read in groups,
/// and one file that cannot be backed up is recorded and skipped instead of
/// ending the run.
class SyncEngine {
  SyncEngine({
    required this.client,
    required this.access,
    required this.journal,
    required this.progress,
    required this.check,
    required this.onChanged,
    DateTime Function()? clock,
    Future<void> Function(Duration)? pause,
    this.maxUploads,
    this.prefetch = 0,
    this.bigFile = 512 * 1024 * 1024,
    this.resumableFrom = 64 * 1024 * 1024,
    this.stagedBudget = 1024 * 1024 * 1024,
  }) : _clock = clock ?? DateTime.now,
       _pause = pause ?? Future<void>.delayed;

  final CloudBackend client;
  final FolderAccess access;
  final SyncJournal journal;
  final SyncProgress progress;

  /// Throws [SyncStopped] when the run should end. Called between every step.
  final void Function(FolderPair pair) check;
  final void Function() onChanged;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _pause;

  /// The most uploads at once. Without it, a backup keeps to the number its
  /// settings start with; the app passes what the device allows.
  final int? maxUploads;

  /// Files to copy and check ahead of the uploads, beyond those uploading.
  final int prefetch;

  /// Files larger than this copy one at a time, so they cannot take every copy
  /// place from the small ones.
  final int bigFile;

  /// Files at least this large are uploaded in pieces where the server allows.
  final int resumableFrom;

  /// How much temporary copy space the files in hand may take together.
  final int stagedBudget;
  late AdaptiveLimit _limit;

  DateTime _notified = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _networkChecked;

  /// The paths of every file on the device this run, to tell a file that moved
  /// from one that was copied.
  Set<String> _present = const {};

  void _status(String phase) {
    progress.phase = phase;
    onChanged();
  }

  /// Tells the screen something changed, at most a few times a second, so a
  /// fast run does not spend its time redrawing.
  void _tick() {
    final now = _clock();
    if (now.difference(_notified) < const Duration(milliseconds: 250)) return;
    _notified = now;
    progress.lastChange = now.toUtc();
    onChanged();
  }

  Future<void> run(Account session, FolderPair pair) async {
    check(pair);
    checkSyncPath(pair.cloudRoot);
    validateConcurrency(pair.uploadConcurrency);
    _status('Checking Wi-Fi');
    await _requireNetwork(pair, fresh: true);
    _status('Reading selected device folder');
    // A complete inventory precedes any transfer, so a permission error is
    // never mistaken for an empty source.
    final local = await _scanDevice(pair);
    progress.found = local.length;
    progress.note('Found ${local.length} files');
    _present = {for (final item in local) item.key};
    _status('Checking what is already backed up');
    final plan = await _classify(pair, local);
    final todo = plan.todo;
    progress
      ..alreadyBackedUp = plan.alreadyBackedUp
      ..blocked = plan.blocked.length
      ..toUpload = todo.length
      ..bytesTotal = todo.any((item) => item.entry.size < 0) ? 0 : _bytes(todo);
    _status('Preparing the destination');
    if (client is! MediaLibraryProvider) await _ensureCloudRoot(session, pair);
    if (todo.isNotEmpty) {
      await _upload(session, pair, todo);
    }
    check(pair);
  }

  Future<void> _requireNetwork(FolderPair pair, {bool fresh = false}) async {
    check(pair);
    if (!pair.wifiOnly) return;
    final now = _clock();
    // Asking the phone for every file would cost more than the check is worth.
    if (!fresh &&
        _networkChecked != null &&
        now.difference(_networkChecked!) < const Duration(seconds: 10)) {
      return;
    }
    if (!(await access.conditions()).wifi) {
      throw const WifiUnavailable();
    }
    _networkChecked = now;
  }

  /// Every file under the device folder that the pair's rules allow.
  Future<List<_Item>> _scanDevice(FolderPair pair) async {
    final album = pair.folder.kind == DeviceSourceKind.photoAlbum;
    final found = <_Item>[];
    final folders = <List<String>>[[]];
    var visited = 0;
    while (folders.isNotEmpty) {
      check(pair);
      if (++visited > _maxEntries) throw _tooLarge();
      final path = folders.removeLast();
      for (final item in await access.list(pair.folder.token, path)) {
        final child = [...path, item.name];
        checkSyncPath(child);
        if (child.length > _maxDepth || found.length > _maxEntries) {
          throw _tooLarge();
        }
        if (item.directory) {
          if (pair.rules.visits(child)) folders.add(child);
          continue;
        }
        if (!pair.rules.allows(child, contentType: item.contentType)) continue;
        if (client is MediaLibraryProvider &&
            !TakeoutArchive.isMedia(item.name) &&
            !item.contentType.startsWith('image/') &&
            !item.contentType.startsWith('video/')) {
          continue;
        }
        if (item.modified <= 0) {
          throw const FormatException(
            'The folder provider supplies no file modification date.',
          );
        }
        // Photos reports no size, but always a revision to detect changes.
        final sizeKnown =
            item.size >= 0 ||
            (album && item.size == -1 && item.revision?.isNotEmpty == true);
        if (!sizeKnown) {
          throw const FormatException(
            'The folder provider supplies no file size.',
          );
        }
        found.add(_Item(child, item));
      }
    }
    return found;
  }

  /// Works out which files need uploading: those with no receipt for their
  /// current version, newest first so recent photos arrive soonest. Receipts
  /// are read in groups, so the cost grows with the library, not with the
  /// library times the number of queries.
  Future<_Plan> _classify(FolderPair pair, List<_Item> local) async {
    final todo = <_Item>[];
    final backedUp = <_Item>[];
    final blocked = <_Item>[];
    final anyFailures = await journal.failureCount(pair.id) > 0;
    const group = 400;
    for (var start = 0; start < local.length; start += group) {
      check(pair);
      final chunk = local.sublist(
        start,
        (start + group).clamp(0, local.length),
      );
      final receipts = await journal.receiptsFor(pair.id, [
        for (final item in chunk) item.path,
      ]);
      final failures = anyFailures
          ? await journal.failuresFor(pair.id, [
              for (final item in chunk) item.path,
            ])
          : const <String, StoredFailure>{};
      for (final item in chunk) {
        final version = item.entry.version;
        final receipt = receipts[item.key];
        if (receipt != null &&
            receipt.version == version &&
            (!receipt.metadataOnly ||
                (pair.trustNameSize && receipt.fingerprint != null))) {
          backedUp.add(item);
          continue;
        }
        final failure = failures[item.key];
        if (failure != null) {
          item.hadFailure = true;
          if (failure.code != 'network' &&
              failure.version == version &&
              failure.attempts >= _maxAttempts) {
            blocked.add(item);
            continue;
          }
        }
        item.previous = receipts[item.key];
        todo.add(item);
      }
    }
    todo.sort((a, b) => b.entry.modified.compareTo(a.entry.modified));
    return _Plan(todo, backedUp, blocked);
  }

  static int _bytes(List<_Item> items) =>
      items.fold(0, (sum, i) => sum + (i.entry.size > 0 ? i.entry.size : 0));

  /// Where each file the pair covers stands, without doing anything: on the
  /// server, waiting to be uploaded, or failed. It reads the device and the saved
  /// records the way a run does, and nothing else.
  Future<List<FileMark>> marks(FolderPair pair) async {
    check(pair);
    final plan = await _classify(pair, await _scanDevice(pair));
    FileMark mark(_Item item, BackupState state) => FileMark(
      id: item.entry.id,
      name: item.entry.name,
      size: item.entry.size,
      state: state,
    );
    return [
      for (final item in plan.backedUp) mark(item, BackupState.backedUp),
      for (final item in plan.todo)
        mark(item, item.hadFailure ? BackupState.failed : BackupState.waiting),
      for (final item in plan.blocked) mark(item, BackupState.failed),
    ];
  }

  /// Works out what a run would do, without doing any of it. It reads the
  /// device and the saved records and asks the server one question, whether
  /// the destination exists; it uploads nothing, creates nothing and records
  /// nothing.
  Future<BackupPreview> preview(Account session, FolderPair pair) async {
    check(pair);
    checkSyncPath(pair.cloudRoot);
    validateConcurrency(pair.uploadConcurrency);
    final local = await _scanDevice(pair);
    final plan = await _classify(pair, local);
    final shares = <String, (int, int)>{};
    DateTime? oldest;
    DateTime? newest;
    for (final item in plan.todo) {
      final folder = item.path.length > 1
          ? item.path.first
          : pair.directDestination
          ? (pair.remote.lastOrNull ?? '/')
          : pair.folder.name;
      final share = shares[folder] ?? (0, 0);
      shares[folder] = (
        share.$1 + 1,
        share.$2 + (item.entry.size > 0 ? item.entry.size : 0),
      );
      final when = DateTime.fromMillisecondsSinceEpoch(item.entry.modified);
      if (oldest == null || when.isBefore(oldest)) oldest = when;
      if (newest == null || when.isAfter(newest)) newest = when;
    }
    bool? exists;
    try {
      if (client is! MediaLibraryProvider) {
        exists = (await client.stat(session, pair.cloudRoot)) != null;
      }
    } on Object {
      // The preview is still useful without the server.
    }
    final folders =
        [
          for (final MapEntry(key: name, value: share) in shares.entries)
            FolderShare(name, share.$1, share.$2),
        ]..sort(
          (a, b) => b.bytes != a.bytes
              ? b.bytes.compareTo(a.bytes)
              : b.files.compareTo(a.files),
        );
    return BackupPreview(
      found: local.length,
      alreadyBackedUp: plan.alreadyBackedUp,
      toUpload: plan.todo.length,
      bytes: _bytes(plan.todo),
      blocked: plan.blocked.length,
      folders: folders,
      oldest: oldest,
      newest: newest,
      destinationExists: exists,
    );
  }

  /// Makes sure the pair's cloud folder exists, creating it when it does not.
  Future<void> _ensureCloudRoot(Account session, FolderPair pair) async {
    final root = await client.stat(session, pair.cloudRoot);
    check(pair);
    if (root == null) {
      await client.ensureFolder(session, pair.cloudRoot);
    } else if (!root.isDirectory) {
      throw const FormatException(
        'A file blocks the selected folder name on the server. Choose another destination.',
      );
    }
  }

  Future<void> _upload(
    Account session,
    FolderPair pair,
    List<_Item> todo,
  ) async {
    _limit = AdaptiveLimit(
      start: pair.uploadConcurrency,
      max: maxUploads ?? pair.uploadConcurrency,
      clock: _clock,
    );
    final worker = _Uploader(this, session, pair, _limit);
    try {
      // Files already in the cloud are settled first, so only the rest upload.
      _status('Checking cloud copies');
      final settled = client is MediaLibraryProvider
          ? <_Item>{}
          : await worker.settleExisting(todo);
      todo.removeWhere(settled.contains);
      progress.note(
        '${progress.alreadyBackedUp + settled.length} already saved · ${todo.length} remaining',
      );
      if (todo.isEmpty) return;
      // Recognised and moved files already count towards the original totals.
      progress.begin(_clock());
      _status('Uploading');
      // More workers than uploads at once: while some files upload, others are
      // being copied off the phone and checked, so the connection is never
      // waiting for the next file.
      await runConcurrently(todo, _limit.max + prefetch, worker.upload);
    } finally {
      await worker.finish(todo);
    }
  }
}

/// One run's uploads: sends each file, with retries, and records the outcome.
class _Uploader {
  _Uploader(this.engine, this.session, this.pair, this.limit);

  final SyncEngine engine;
  final Account session;
  final FolderPair pair;
  final AdaptiveLimit limit;
  final FailureBreaker _breaker = FailureBreaker();

  /// Folders known to exist, so a folder is checked once however many files go
  /// into it. A creation in progress is shared by the workers waiting on it.
  final Map<String, Future<void>> _folders = {};

  /// Content being sent right now, by fingerprint.
  final Map<String, Future<void>> _sending = {};

  /// Cloud comparison and upload share one owner for each fingerprint. Two
  /// identical files must not both try to move the same remote copy.
  Future<T> _withFingerprint<T>(String key, Future<T> Function() work) async {
    for (
      var running = _sending[key];
      running != null;
      running = _sending[key]
    ) {
      await running;
      engine.check(pair);
    }
    final done = Completer<void>();
    _sending[key] = done.future;
    try {
      return await work();
    } finally {
      _sending.remove(key);
      done.complete();
    }
  }

  final List<Receipt> _pending = [];
  DateTime _flushed = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _saved = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _writing = Future<void>.value();

  CloudBackend get _client => engine.client;
  FolderAccess get _access => engine.access;
  SyncJournal get _journal => engine.journal;
  SyncProgress get _progress => engine.progress;

  /// Checksums use the device's cores.
  late final Gate _checks = Gate(AdaptiveLimit.deviceMax.clamp(2, 4));

  // Verification that needs full file downloads has its own network budget.
  // Start conservatively, then grow only when throughput improves.
  late final _reads = AdaptiveLimit(
    start: limit.max.clamp(1, 4),
    max: limit.max,
    clock: engine._clock,
  );

  /// Small and large files compete for different things, so each kind has its
  /// own copy places, room for held copies and upload places, and a large file
  /// can never keep the small ones waiting.
  ///
  /// Small files: a few copies at a time, their copies together kept under the
  /// budget, and uploads at the pace the connection allows.
  late final _Lane _small = _Lane(
    copies: Gate(3),
    held: ByteBudget(engine.stagedBudget),
    uploads: limit,
  );

  /// Large files: one copy and one upload at a time, and two copies held, so
  /// the next can be copied while the last uploads.
  final _Lane _large = _Lane(
    copies: Gate(1),
    held: HeldCount(2),
    uploads: Gate(1),
  );

  _Lane _laneFor(int size) => size > engine.bigFile ? _large : _small;

  /// Runs one stage of a file's backup, which the file shows while it lasts.
  Future<T> _stage<T>(
    ActiveFile file,
    String step,
    Future<T> Function() run,
  ) async {
    file.step = step;
    engine._tick();
    try {
      return await run();
    } finally {
      engine._tick();
    }
  }

  /// Sends a file once one of the upload places is free.
  Future<T> _sendFile<T>(
    ActiveFile file,
    _Lane lane,
    Future<T> Function() send,
  ) async {
    // Copied and checked, and waiting for a place to upload.
    file.step = ActiveFile.queue;
    engine._tick();
    await lane.uploads.acquire();
    try {
      engine.check(pair);
      return await _stage(file, ActiveFile.upload, send);
    } finally {
      lane.uploads.release();
    }
  }

  Future<void> upload(_Item item) async {
    try {
      await _attempts(item);
    } finally {
      await _release(item);
    }
  }

  // Retire partial progress in the same turn that credits the whole file.
  void _finishRow(_Item item) {
    final row = item.active;
    if (row != null) _progress.finish(row);
    item.active = null;
  }

  /// Lets go of what a file held while it was tried: its row, its temporary
  /// copy and its share of the copy space. Retries reuse these, so they are only
  /// given back once the file is finished with, whichever way.
  Future<void> _release(_Item item) async {
    _finishRow(item);
    final copy = item.staged;
    item
      ..staged = null
      ..fingerprint = null;
    try {
      if (copy != null) await _access.discard(copy);
    } finally {
      if (item.reserved != null) item.lane?.held.release(item.reserved!);
      item
        ..reserved = null
        ..lane = null;
    }
  }

  Future<void> _attempts(_Item item) async {
    engine.check(pair);
    for (var attempt = 0; ; attempt++) {
      try {
        await _send(item);
        _breaker.succeeded();
        if (item.hadFailure) await _journal.clearFailure(pair.id, item.path);
        return;
      } on SyncStopped {
        rethrow;
      } on WifiUnavailable {
        rethrow;
      } on Object catch (error) {
        final kind = classifyFailure(error);
        if (kind == FailureKind.fatal) rethrow;
        if (kind == FailureKind.transient) {
          limit.struggled();
          final wait = retryDelay(attempt);
          if (wait != null) {
            _progress.retrying++;
            _progress.note(
              'Connection interrupted · retrying in ${wait.inSeconds} seconds',
            );
            engine._tick();
            try {
              await _wait(wait);
            } finally {
              _progress.retrying--;
            }
            continue;
          }
        }
        await _fail(
          item,
          error,
          attempt + 1,
          connection: kind == FailureKind.transient,
        );
        return;
      }
    }
  }

  /// Waits for [duration] in short steps, so a stop request is still heard.
  Future<void> _wait(Duration duration) async {
    var left = duration;
    const step = Duration(milliseconds: 500);
    while (left > Duration.zero) {
      engine.check(pair);
      final now = left < step ? left : step;
      await engine._pause(now);
      left -= now;
    }
  }

  /// Records that [item] could not be backed up and moves on. A run that keeps
  /// failing for a reason that is not about the file stops instead.
  Future<void> _fail(
    _Item item,
    Object error,
    int attempts, {
    required bool connection,
  }) async {
    final failure = connection
        ? FileFailure(
            path: item.path,
            message:
                'The connection was interrupted. The file will be retried.',
            attempts: attempts,
            code: 'network',
          )
        : describeFileFailure(item.path, error, attempts: attempts);
    if (connection) _progress.connectionFailed = true;
    _progress.failed++;
    await _journal.recordFailure(pair.id, failure, item.entry.version);
    if (_breaker.failed(failure.message, connection: connection)) {
      throw CloudException(_breaker.message, retryable: connection);
    }
  }

  /// Takes a file off the phone. A device that can say how far a copy has got
  /// shows it on the file's row while it goes.
  Future<File> _copyOut(
    List<String> path,
    DeviceEntry file,
    ActiveFile active,
  ) {
    return switch (_access) {
      final CopyProgress tracked => tracked.exportTracked(
        pair.folder.token,
        path,
        file,
        (bytes) {
          active.copied = bytes;
          engine._tick();
        },
      ),
      final access => access.export(pair.folder.token, path, file),
    };
  }

  Future<void> _send(_Item item) async {
    final path = item.path;
    final file = item.entry;
    await engine._requireNetwork(pair);
    final active = item.active ??= _progress.start(file.name, file.size);
    final meter = _Meter(active, _progress, engine);
    final lane = item.lane ??= _laneFor(file.size);
    if (item.reserved == null) {
      final reserved = file.size > 0 ? file.size : 0;
      await lane.held.acquire(reserved);
      item.reserved = reserved;
    }
    try {
      // A retry after a dropped connection uses the copy already made, as long
      // as it is still there, instead of taking the file off the phone again.
      final kept = item.staged;
      final copy = kept != null && await kept.exists()
          ? kept
          : await () async {
              await lane.copies.acquire();
              try {
                return await _stage(
                  active,
                  ActiveFile.copy,
                  () => _copyOut(path, file, active),
                );
              } finally {
                lane.copies.release();
              }
            }();
      if (!identical(copy, kept)) item.fingerprint = null;
      item.staged = copy;
      active.copied = file.size > 0 ? file.size : active.copied;
      engine.check(pair);
      final size = await copy.length();
      active.size = size;
      if (file.size >= 0 && size != file.size) {
        throw const FormatException(
          'The source changed while preparing it. Run again.',
        );
      }
      if (_client case final MediaLibraryProvider provider) {
        // A photo server controls storage paths. Its own content hash and
        // chunk acknowledgement replace WebDAV matching, moves and writes.
        await engine._requireNetwork(pair);
        final result = await _sendFile(
          active,
          lane,
          () => provider.importMedia(
            session,
            file.name,
            size,
            () => copy.openRead(),
            progress: meter.reached,
            check: () => engine.check(pair),
          ),
        );
        await _record(
          item,
          [result.id],
          'media:${result.id}|$size',
          null,
          size,
        );
        _finishRow(item);
        if (result.duplicate) {
          _progress.wasOnServer(size, engine._clock());
        } else {
          _progress.uploaded(size, engine._clock());
          limit.sent(size);
        }
        engine._tick();
        return;
      }
      final fingerprint =
          item.fingerprint ??
          await _stage<String>(active, ActiveFile.check, () async {
            await _checks.acquire();
            try {
              // A device that fingerprinted the file while copying it already
              // knows; reading it again is only the fallback.
              final access = _access;
              final known = switch (access) {
                final StagedChecksums checks => await checks.checksumOf(copy),
                _ => null,
              };
              return known ?? await fingerprintOf(copy);
            } finally {
              _checks.release();
            }
          });
      item.fingerprint = fingerprint;
      active.step = ActiveFile.queue;
      engine.check(pair);
      if (await _sameFile(item, fingerprint, size, copy, meter)) return;
      // Files with the same content are sent one at a time: while one is on its
      // way, the others wait and then reuse it, so identical photos are stored
      // once however many are in flight.
      await _withFingerprint<void>(fingerprint, () async {
        // The same content may already be on the server under another path: a
        // photo that moved on the device, or a copy of one. Recognise it.
        if (await _reuseKnown(item, fingerprint, size)) return;
        if (item.checkedFingerprint != fingerprint &&
            await _alreadyInCloud(item, fingerprint, size)) {
          return;
        }
        var target = path;
        for (var renamed = 0; ; renamed++) {
          await _ensureParents(target);
          engine.check(pair);
          await engine._requireNetwork(pair);
          try {
            final result = await _sendFile(
              active,
              lane,
              () => switch (_client) {
                // A large file goes in pieces, so a dropped connection costs
                // the piece in flight and not the whole file.
                final ResumableUploads pieces
                    when size >= engine.resumableFrom =>
                  pieces.uploadResumable(
                    session,
                    [...pair.cloudRoot, ...target],
                    (start, end) => copy.openRead(start, end),
                    size,
                    sha1: fingerprint,
                    modified: DateTime.fromMillisecondsSinceEpoch(
                      file.modified,
                    ),
                    onProgress: meter.reached,
                  ),
                final client => client.uploadNew(
                  session,
                  [...pair.cloudRoot, ...target],
                  meter.watch(copy.openRead()),
                  size,
                  sha1: fingerprint,
                  modified: DateTime.fromMillisecondsSinceEpoch(file.modified),
                ),
              },
            );
            final etag = result.etag;
            if (etag == null || etag.isEmpty) {
              throw const FormatException(
                'The server did not supply a file revision. Sync stopped safely.',
              );
            }
            await _record(
              item,
              target,
              '$etag|$size',
              fingerprint,
              size,
              uploaded: true,
            );
            _finishRow(item);
            _progress.uploaded(size, engine._clock());
            limit.sent(size);
            engine._tick();
            return;
          } on CloudException catch (error) {
            if (error.statusCode != 412) rethrow;
            // Something is already there. The same file means an earlier run
            // uploaded it and lost its receipt; anything else keeps both.
            final existing = await _client.stat(session, [
              ...pair.cloudRoot,
              ...target,
            ]);
            if (existing != null &&
                !existing.isDirectory &&
                existing.size == size &&
                existing.etag?.isNotEmpty == true &&
                await _holds(existing, [
                  ...pair.cloudRoot,
                  ...target,
                ], fingerprint)) {
              await _record(
                item,
                target,
                '${existing.etag}|${existing.size}',
                fingerprint,
                size,
              );
              _finishRow(item);
              _progress.wasOnServer(size, engine._clock());
              engine._tick();
              return;
            }
            if (renamed >= 3) {
              throw CloudException(
                'No free name was found for ${path.last} on the server.',
              );
            }
            target = _conflict(target);
          }
        }
      });
    } finally {
      if (item.active != null) active.waitForRetry();
    }
  }

  /// Handles a file this backup stored before and whose version has changed.
  ///
  /// If the content is the same, only the device's bookkeeping changed (a
  /// photo that was touched): the receipt is renewed and nothing is uploaded.
  /// If the content changed, it is an edit: when the server still holds what
  /// was uploaded, the new content becomes a new version of that same file.
  /// When the server copy is gone or changed this returns false, and the file
  /// is uploaded as new, keeping both.
  Future<bool> _sameFile(
    _Item item,
    String fingerprint,
    int size,
    File staged,
    _Meter meter,
  ) async {
    final before = item.previous;
    if (before == null || before.metadataOnly) return false;
    if (before.fingerprint == fingerprint) {
      await _record(
        item,
        before.target,
        before.targetVersion,
        fingerprint,
        size,
        verifiedRevision: before.verifiedRevision,
      );
      _finishRow(item);
      _progress.wasOnServer(size, engine._clock());
      engine._tick();
      return true;
    }
    final at = [...pair.cloudRoot, ...before.target];
    final here = await _client.stat(session, at);
    final etag = here?.etag;
    if (here == null ||
        here.isDirectory ||
        etag == null ||
        etag.isEmpty ||
        !before.targetVersion.startsWith('$etag|')) {
      return false;
    }
    engine.check(pair);
    await engine._requireNetwork(pair);
    try {
      final result = await _sendFile(
        meter.file,
        item.lane!,
        () => _client.uploadNew(
          session,
          at,
          meter.watch(staged.openRead()),
          size,
          sha1: fingerprint,
          modified: DateTime.fromMillisecondsSinceEpoch(item.entry.modified),
          replacing: etag,
        ),
      );
      final next = result.etag;
      if (next == null || next.isEmpty) {
        throw const FormatException(
          'The server did not supply a file revision. Sync stopped safely.',
        );
      }
      await _record(
        item,
        before.target,
        '$next|$size',
        fingerprint,
        size,
        uploaded: true,
      );
      _finishRow(item);
      _progress.uploaded(size, engine._clock());
      limit.sent(size);
      engine._tick();
      return true;
    } on CloudException catch (error) {
      if (error.statusCode == 412) return false;
      rethrow;
    }
  }

  /// Handles a file whose content this backup has already stored.
  ///
  /// If the earlier file is still on the device, this is a copy: it is recorded
  /// against the same server file and nothing is uploaded. If the earlier file
  /// is gone, the file moved, and the server copy is moved to match. A move only
  /// happens when the server still holds exactly what was uploaded and the new
  /// place is free; otherwise this returns false and the file is uploaded.
  Future<bool> _reuseKnown(_Item item, String fingerprint, int size) async {
    // Flushing removes the batch from _pending before SQLite can see it.
    await _writing;
    final known = [
      // Receipts still waiting to be saved count: two identical files in one
      // run must not both be uploaded.
      for (final r in _pending)
        if (r.fingerprint == fingerprint) r,
      ...await _journal.receiptsWithFingerprint(pair.id, fingerprint),
    ];
    final others = [
      for (final r in known)
        if (!r.metadataOnly && _pathKey(r.path) != item.key) r,
    ];
    if (others.isEmpty) return false;
    final stillThere = others.where(
      (r) => engine._present.contains(_pathKey(r.path)),
    );
    if (stillThere.isNotEmpty) {
      final original = stillThere.first;
      await _record(
        item,
        original.target,
        original.targetVersion,
        fingerprint,
        size,
        verifiedRevision: original.verifiedRevision,
      );
      _finishRow(item);
      _progress.wasOnServer(size, engine._clock());
      engine._tick();
      return true;
    }
    final earlier = others.first;
    final from = [...pair.cloudRoot, ...earlier.target];
    final here = await _client.stat(session, from);
    final unchanged =
        here != null &&
        !here.isDirectory &&
        (here.sha1 == fingerprint ||
            (here.sha1 == null &&
                '${here.etag}|${here.size}' == earlier.targetVersion));
    if (!unchanged) return false;
    final destination = item.path;
    await _ensureParents(destination);
    engine.check(pair);
    try {
      await _client.move(
        session,
        CloudFile(path: from, name: from.last, isDirectory: false),
        [...pair.cloudRoot, ...destination],
      );
    } on CloudException catch (error) {
      // Something is in the way. Upload as usual, which keeps both.
      if (error.statusCode == 412) return false;
      rethrow;
    }
    // The server gives a moved file a new revision, so record the real one.
    final landed = await _client.stat(session, [
      ...pair.cloudRoot,
      ...destination,
    ]);
    final revision = landed?.etag;
    await _journal.moveReceipt(
      pair.id,
      earlier.path,
      Receipt(
        path: item.path,
        version: item.entry.version,
        target: destination,
        targetVersion: revision == null || revision.isEmpty
            ? earlier.targetVersion
            : '$revision|${landed!.size}',
        fingerprint: fingerprint,
        size: size,
      ),
    );
    _finishRow(item);
    _progress.wasMoved(size, engine._clock());
    engine._tick();
    return true;
  }

  /// Keep the local hash for later verification, but never treat it as proof
  /// of the remote content. Strict mode still checks the server copy.
  Future<bool> _trustListed(
    _Item item,
    RemoteChecksum? file,
    int size,
    String? fingerprint,
  ) async {
    if (!pair.trustNameSize ||
        (item.previous != null &&
            (!item.previous!.metadataOnly ||
                item.previous!.version != item.entry.version)) ||
        file == null ||
        size < 0 ||
        file.size != size ||
        file.modified == null ||
        file.etag?.isNotEmpty != true ||
        (item.entry.modified - file.modified!.millisecondsSinceEpoch).abs() >
            1000) {
      return false;
    }
    if (file.sha1 != null && fingerprint != null && file.sha1 != fingerprint) {
      return false;
    }
    await _record(
      item,
      item.path,
      'metadata:${file.etag}|$size',
      fingerprint,
      size,
      verifiedRevision: file.etag?.startsWith('W/') == true ? null : file.etag,
    );
    _finishRow(item);
    _progress.wasOnServer(size, engine._clock());
    return true;
  }

  /// Whether the cloud already holds this content in the file's folder: by a
  /// stored SHA-1, or by downloading one same-size look-alike with no stored
  /// SHA-1. A match is recorded, so nothing is sent for it.
  Future<bool> _alreadyInCloud(_Item item, String fingerprint, int size) async {
    final path = item.path;
    final folder = await _listingOf([
      ...pair.cloudRoot,
      ...path.sublist(0, path.length - 1),
    ]);
    final twin = folder?.bySha1[fingerprint];
    final sameNamed = folder?.byName[path.last];
    // Prefer an available checksum over any metadata shortcut.
    if (twin == null &&
        sameNamed?.sha1 == null &&
        await _trustListed(item, sameNamed, size, fingerprint)) {
      return true;
    }
    // Verify at most one copy without a checksum, preferring the same name.
    final candidate =
        twin ??
        (sameNamed != null && sameNamed.sha1 == null && sameNamed.size == size
            ? sameNamed
            : folder?.unhashedBySize[size]);
    if (candidate != null) {
      final here = candidate.etag?.isNotEmpty == true && candidate.size >= 0
          ? RemoteStat(
              isDirectory: false,
              size: candidate.size,
              etag: candidate.etag,
              sha1: candidate.sha1,
            )
          : await _client.stat(session, candidate.path);
      if (here == null ||
          here.isDirectory ||
          here.size != size ||
          here.etag?.isNotEmpty != true) {
        return false;
      }
      if (!await _holds(here, candidate.path, fingerprint)) return false;
      await _record(
        item,
        candidate.path.sublist(pair.cloudRoot.length),
        '${here.etag}|${here.size}',
        fingerprint,
        size,
        verifiedRevision: here.etag,
      );
      _finishRow(item);
      _progress.wasOnServer(size, engine._clock());
      return true;
    }
    return false;
  }

  /// Settles the files already in the cloud before any upload starts, and
  /// returns them. A file is copied and hashed only when its folder holds a
  /// file of the same size. Keep at most one wave of unmatched copies so a
  /// large existing folder cannot fill temporary storage before uploads start.
  Future<Set<_Item>> settleExisting(List<_Item> items) async {
    final settled = <_Item>{};
    var kept = 0;
    var bytes = 0;
    await runConcurrently(items, limit.max, (item) async {
      await engine._requireNetwork(pair);
      try {
        if (await _settleOne(item)) settled.add(item);
      } on SyncStopped {
        rethrow;
      } on Object catch (error) {
        if (classifyFailure(error) == FailureKind.fatal) rethrow;
        // The upload reports a file it cannot read, as it always has.
        await _release(item);
      }
      if (settled.contains(item)) {
        await _release(item);
      } else if (item.staged != null) {
        final size = item.entry.size;
        if (size < 0 ||
            size > engine.bigFile ||
            kept >= limit.max + engine.prefetch ||
            bytes + size > engine.stagedBudget) {
          await _release(item);
        } else {
          kept++;
          bytes += size;
        }
      }
      _progress.cloudChecked++;
      engine._tick();
    });
    return settled;
  }

  Future<bool> _settleOne(_Item item) async {
    final expected = item.entry.size;
    final folder = await _listingOf([
      ...pair.cloudRoot,
      ...item.path.sublist(0, item.path.length - 1),
    ]);
    if (folder == null) return false;
    final sameNamed = folder.byName[item.path.last];
    if (await _trustListed(
      item,
      sameNamed,
      expected,
      item.previous?.fingerprint,
    )) {
      return true;
    }
    if (expected < 0 ? sameNamed == null : !folder.sizes.contains(expected)) {
      return false;
    }
    // PhotoKit may not provide a local size. A matching server name still
    // lets us keep large videos out of the small-file copy slots.
    final estimate = expected < 0
        ? sameNamed!.size.clamp(0, engine.bigFile + 1)
        : expected;
    _progress.note(_copyReason(item, sameNamed, expected));
    final lane = _laneFor(estimate);
    await lane.held.acquire(estimate);
    try {
      return await _compareContent(item, lane, expected);
    } finally {
      lane.held.release(estimate);
    }
  }

  String _copyReason(_Item item, RemoteChecksum? file, int size) {
    if (file == null) {
      return 'Copied to compare: no file with this name on server';
    }
    if (file.size != size) {
      return 'Copied to compare: server size ${file.size} differs from $size';
    }
    final serverMs = file.modified?.millisecondsSinceEpoch;
    if (serverMs == null) {
      return 'Copied to compare: server has no modified time';
    }
    final diff = item.entry.modified - serverMs;
    if (diff.abs() > 1000) {
      return 'Copied to compare: date differs by ${(diff / 1000).toStringAsFixed(0)} s';
    }
    return 'Copied to compare: name, size and date match but checksum rules apply';
  }

  Future<bool> _compareContent(_Item item, _Lane lane, int expected) async {
    final active = item.active ??= _progress.start(item.entry.name, expected);
    await lane.copies.acquire();
    final File copy;
    try {
      engine.check(pair);
      copy = item.staged = await _stage<File>(
        active,
        ActiveFile.copy,
        () => _copyOut(item.path, item.entry, active),
      );
    } finally {
      lane.copies.release();
    }
    final size = await copy.length();
    active.size = size;
    if (expected >= 0 && size != expected) {
      throw const FormatException('Source changed during comparison.');
    }
    final fingerprint = item.fingerprint = await _stage<String>(
      active,
      ActiveFile.check,
      () async {
        await _checks.acquire();
        try {
          engine.check(pair);
          return await _fingerprintOf(copy);
        } finally {
          _checks.release();
        }
      },
    );
    engine.check(pair);
    // A file moved or copied on the device is recognised first, so it moves
    // on the server rather than being recorded in its old place.
    final matched = await _withFingerprint(
      fingerprint,
      () async =>
          await _reuseKnown(item, fingerprint, size) ||
          await _alreadyInCloud(item, fingerprint, size),
    );
    if (matched) return true;
    item.checkedFingerprint = fingerprint;
    active.step = ActiveFile.queue;
    return false;
  }

  /// The SHA-1 of a copy: the one the device took while copying, or else read
  /// from the copy.
  Future<String> _fingerprintOf(File copy) async {
    final known = switch (_access) {
      final StagedChecksums checks => await checks.checksumOf(copy),
      _ => null,
    };
    return known ?? await fingerprintOf(copy);
  }

  /// The files of one cloud folder with their stored SHA-1s, listed once per
  /// run. Null when the provider cannot list checksums, so the upload checks
  /// its target as it always has.
  final Map<String, Future<_Listing?>> _listings = {};

  Future<_Listing?> _listingOf(List<String> folder) =>
      _listings.putIfAbsent(_pathKey(folder), () => _readListing(folder));

  Future<_Listing?> _readListing(List<String> folder) async {
    final CloudChecksums? checks = switch (_client) {
      final CloudChecksums c => c,
      _ => null,
    };
    if (checks == null) return null;
    try {
      final listing = await checks.checksumListing(session, folder);
      return _Listing(listing.files);
    } on CloudException catch (error) {
      if (classifyFailure(error) == FailureKind.fatal) rethrow;
      return _Listing(const []);
    }
  }

  Future<bool> _holds(
    RemoteStat existing,
    List<String> path,
    String fingerprint,
  ) async {
    if (existing.sha1 != null) return existing.sha1 == fingerprint;
    await _reads.acquire();
    try {
      engine.check(pair);
      final etag = existing.etag;
      final download = await _client.download(
        session,
        CloudFile(path: path, name: path.last, isDirectory: false),
        expectedRevision:
            etag != null && etag.isNotEmpty && !etag.startsWith('W/')
            ? etag
            : null,
      );
      final actual = await fingerprintOfStream(
        download.stream.timeout(const Duration(seconds: 45)),
      );
      _reads.sent(existing.size);
      return actual == fingerprint;
    } on Object catch (error) {
      if (classifyFailure(error) == FailureKind.transient) _reads.struggled();
      rethrow;
    } finally {
      _reads.release();
    }
  }

  List<String> _conflict(List<String> path) {
    _progress.conflicts++;
    return conflictName(path, 'device');
  }

  /// Makes sure every folder above [target] exists, checking each folder once.
  Future<void> _ensureParents(List<String> target) async {
    for (var depth = 1; depth < target.length; depth++) {
      final folder = target.take(depth).toList();
      final key = _pathKey(folder);
      final known = _folders[key];
      if (known != null) {
        await known;
        continue;
      }
      final creating = _ensureFolder(folder);
      _folders[key] = creating;
      try {
        await creating;
      } on Object {
        // Let the next file try again.
        _folders.remove(key);
        rethrow;
      }
    }
  }

  Future<void> _ensureFolder(List<String> folder) async {
    final path = [...pair.cloudRoot, ...folder];
    final found = await _client.stat(session, path);
    if (found == null) {
      await _client.ensureFolder(session, path);
    } else if (!found.isDirectory) {
      throw const FormatException(
        'A file blocks a destination folder. Choose another destination.',
      );
    }
  }

  Future<void> _record(
    _Item item,
    List<String> target,
    String version,
    String? fingerprint,
    int size, {
    bool uploaded = false,
    String? verifiedRevision,
  }) async {
    _pending.add(
      Receipt(
        path: item.path,
        version: item.entry.version,
        target: target,
        targetVersion: version,
        verifiedRevision: uploaded
            ? version.split('|').first
            : verifiedRevision,
        cleanupId:
            uploaded &&
                pair.removeAfterUpload &&
                pair.folder.kind != DeviceSourceKind.folder
            ? item.entry.id ?? ''
            : null,
        fingerprint: fingerprint,
        size: size,
      ),
    );
    final now = engine._clock();
    if (_pending.length >= 25 ||
        now.difference(_flushed) > const Duration(seconds: 3)) {
      await _flush();
    }
    if (now.difference(_saved) > const Duration(seconds: 2)) {
      _saved = now;
      await _journal.writeState(pair.id, {
        ..._progress.toJson(),
        'phase': _progress.phase,
      });
    }
  }

  /// Writes the receipts gathered so far, one batch at a time.
  Future<void> _flush() {
    final batch = List.of(_pending);
    _pending.clear();
    _flushed = engine._clock();
    return _writing = _writing.then((_) => _journal.confirmAll(pair.id, batch));
  }

  /// Saves what is left, whether the run finished or stopped.
  Future<void> finish(List<_Item> items) async {
    try {
      await _flush();
    } finally {
      // A stop during comparison can leave copies that never reached upload().
      for (final item in items) {
        if (item.active != null || item.staged != null) await _release(item);
      }
    }
  }
}

/// Runs [work] on every item, at most [concurrency] at a time. The first
/// failure stops new work and is rethrown; a real failure outranks a stop.
Future<void> runConcurrently<T>(
  List<T> items,
  int concurrency,
  Future<void> Function(T item) work,
) async {
  var next = 0;
  Object? failure;
  StackTrace? failureStack;
  Future<void> worker() async {
    while (failure == null && next < items.length) {
      try {
        await work(items[next++]);
      } on Object catch (e, stack) {
        if (failure == null || failure is SyncStopped) {
          failure = e;
          failureStack = stack;
        }
      }
    }
  }

  await Future.wait(List.generate(concurrency, (_) => worker()));
  if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
}

/// Counts the bytes of one file as they are sent, for its row and for the bar.
class _Meter {
  _Meter(this.file, this._progress, this._engine);

  final ActiveFile file;
  final SyncProgress _progress;
  final SyncEngine _engine;

  /// Notes how many bytes of the file are on the server, when they are sent in
  /// pieces and the client counts them.
  void reached(int sent) {
    file.sent = sent;
    _progress.moving(_engine._clock());
    _engine._tick();
  }

  Stream<List<int>> watch(Stream<List<int>> bytes) {
    file.sent = 0;
    return bytes.map((chunk) {
      file.sent += chunk.length;
      _progress.moving(_engine._clock());
      _engine._tick();
      return chunk;
    });
  }
}

/// Index once rather than rescanning a large cloud folder for every photo.
class _Listing {
  _Listing(List<RemoteChecksum> files) {
    for (final file in files) {
      byName[file.path.last] = file;
      sizes.add(file.size);
      if (file.sha1 case final checksum?) {
        bySha1[checksum] = file;
      } else {
        unhashedBySize.putIfAbsent(file.size, () => file);
      }
    }
  }

  final sizes = <int>{};
  final unhashedBySize = <int, RemoteChecksum>{};
  final byName = <String, RemoteChecksum>{};
  final bySha1 = <String, RemoteChecksum>{};
}
