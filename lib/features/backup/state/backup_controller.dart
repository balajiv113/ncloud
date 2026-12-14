import '../background/backup_scheduler.dart';
import '../archive/prepared_import.dart';
import '../archive/export_metadata.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../../models.dart';
import '../platform/device_library.dart';
import '../platform/folder_access.dart';
import 'sync_journal.dart';

import '../../../core/cloud/cloud_backend.dart';
import '../model/backup_id.dart';
import '../engine/pair_policy.dart';
import '../engine/backup_preview.dart';
import '../engine/phone_removal.dart';
import '../engine/sync_engine.dart';
import '../engine/sync_errors.dart';
import '../engine/file_mark.dart';
import '../engine/sync_runner.dart';
import '../model/sync_rules.dart';
import '../platform/sync_background.dart';
import '../platform/backup_notifications.dart';
import '../model/backup_schedule.dart';
import '../platform/sync_run_lock.dart';

export '../platform/folder_access.dart';
export '../engine/sync_engine.dart' show SyncProgress, SyncStopped;
export 'sync_journal.dart';

String _key(List<String> path) => jsonEncode(path);

class BackupScheduleFailure extends CloudException {
  const BackupScheduleFailure(this.pair, String message) : super(message);
  final FolderPair pair;
}

/// A read-only check belongs to the signed-in controller, not the bottom sheet.
class CleanupCheck {
  CleanupCheck(this.pair, this.target, {this.verifyByDownload = false});
  final bool verifyByDownload;
  final FolderPair pair;
  final RemovalTarget target;
  late final Future<RemovalPlan> result;
  int checked = 0;
  late int total = target.files;
  BackupNotifications? notification;
  bool ready = false;
  Object? failure;
}

/// All transfers create new files. No delete, overwrite, MOVE or PROPPATCH
/// operation exists in this engine. A receipt is committed only after transfer.
class BackupController extends ChangeNotifier {
  BackupController({
    required this.client,
    required this.account,
    this.signedInAccount,
    FolderAccess? access,
    SyncJournal? journal,
    bool? android,
    bool? ios,
    SyncBackground? backgroundService,
    BackupScheduler? scheduler,
    SyncRunLock? runLock,
    this.prepareExecution,
    this.importBase,
    FolderAccess Function()? readAccess,
  }) : access = access ?? NativeFolderAccess(),
       _readAccess = readAccess,
       journal = journal ?? SyncJournal(),
       backgroundService = backgroundService ?? NativeSyncBackground(),
       scheduler = scheduler ?? UnsupportedBackupScheduler(),
       runLock =
           runLock ??
           (Platform.isAndroid || Platform.isIOS
               ? NativeSyncRunLock()
               : InProcessSyncRunLock()),
       android = android ?? Platform.isAndroid,
       ios = ios ?? Platform.isIOS;

  final CloudBackend client;
  bool get mediaLibrary => client is MediaLibraryProvider;
  String get serviceName => switch (client) {
    final MediaLibraryProvider provider => provider.serviceName,
    _ => 'Nextcloud',
  };
  final Directory? importBase;
  Completer<void>? _preparing;
  String? importStatus;
  int importDone = 0, importTotal = 0;
  PreparedImport? _preparingSource;
  bool cancellingImport = false;
  DateTime? _extractStarted;
  Duration? get importRemaining {
    if (importDone <= 0 ||
        _extractStarted == null ||
        importDone >= importTotal) {
      return null;
    }
    final elapsed = DateTime.now().difference(_extractStarted!);
    return elapsed.inSeconds < 2
        ? null
        : Duration(
            seconds:
                (elapsed.inSeconds * (importTotal - importDone) / importDone)
                    .ceil(),
          );
  }

  Future<void> cancelImport() async {
    final source = _preparingSource;
    if (source == null || cancellingImport) return;
    cancellingImport = true;
    _notify();
    await source.cancel();
  }

  final Account? Function() account;

  /// Finds a signed-in account by its key, so a rule can run for an account
  /// other than the active one. Null means only the active account is known.
  final Account? Function(String key)? signedInAccount;
  final FolderAccess access;
  final SyncJournal journal;
  final bool android;
  final bool ios;
  final SyncBackground backgroundService;
  final BackupScheduler scheduler;
  final SyncRunLock runLock;
  final Future<void> Function()? prepareExecution;

  /// Makes the device access for reading what a backup covers while a backup
  /// may be running, so reading cannot change the folders that run is skipping.
  final FolderAccess Function()? _readAccess;
  final Map<String, Map<String, dynamic>> results = {};
  List<FolderPair> pairs = [];
  String? error;
  String? activeId;
  String? statusPairId;
  final SyncProgress progress = SyncProgress();
  String get phase => progress.phase;
  set phase(String value) => progress.phase = value;
  int get transferred => progress.transferred;
  int get conflicts => progress.conflicts;
  bool _foreground = true;
  FolderPair? _resumeOnReturn;
  SyncRunner? _runner;
  bool _lastRunStopped = false;
  bool _disposed = false;
  Future<void>? _running;
  Completer<void>? _trashing;
  String? trashingId;
  bool _stopTrash = false;
  Future<void>? _loading;
  String? _owner;
  int _sessionGeneration = 0;
  Timer? _albumTimer;
  Timer? _retryTimer;
  int _networkAttempts = 0;

  bool waitingToRetry(FolderPair pair) {
    final state = results[pair.id];
    return state?['manual'] == true &&
        state?['runRevision'] == pair.revision &&
        state?['cancel'] != true &&
        (state?['status'] == 'interrupted' ||
            (state?['status'] == 'error' &&
                const {'network', 'wifi'}.contains(state?['errorCode'])));
  }

  void _scheduleRecovery() {
    if (_disposed ||
        !_foreground ||
        _retryTimer != null ||
        !pairs.any(waitingToRetry)) {
      return;
    }
    final generation = _sessionGeneration;
    final delay = Duration(
      seconds: [10, 30, 60, 120][_networkAttempts.clamp(0, 3)],
    );
    _retryTimer = Timer(delay, () async {
      _retryTimer = null;
      if (_disposed || !_foreground || generation != _sessionGeneration) return;
      try {
        for (final pair in List.of(pairs)) {
          if (busy ||
              _disposed ||
              !_foreground ||
              generation != _sessionGeneration) {
            break;
          }
          if (!waitingToRetry(pair)) continue;
          if (pair.wifiOnly && !(await access.conditions()).wifi) continue;
          if (!waitingToRetry(pair) ||
              !pairs.contains(pair) ||
              _disposed ||
              !_foreground ||
              generation != _sessionGeneration ||
              busy) {
            continue;
          }
          _networkAttempts++;
          await run(pair);
        }
      } on Object catch (e) {
        if (!_disposed && generation == _sessionGeneration) {
          error = describeSyncError(e, phase: 'resuming backup').message;
          _notify();
        }
      } finally {
        _scheduleRecovery();
      }
    });
  }

  Future<void> cancelRecovery(FolderPair pair) async {
    if (!waitingToRetry(pair)) return;
    if (statusPairId == pair.id) error = null;
    final changes = {
      'status': 'paused',
      'error': null,
      'errorCode': null,
      'cancel': true,
    };
    results[pair.id]?.addAll(changes);
    _notify();
    await journal.writeState(pair.id, changes);
  }

  Future<void>? _automaticTask;
  Future<void>? _batch;
  bool _stopBatch = false;
  final Set<String> queuedIds = {};
  CleanupCheck? cleanup;
  Completer<void>? _checking;
  bool get checkingCleanup => _checking != null;

  CleanupCheck checkCleanup(
    FolderPair pair,
    RemovalTarget target, {
    bool verifyByDownload = false,
  }) {
    final existing = cleanup;
    if (existing != null &&
        existing.pair == pair &&
        existing.target == target &&
        (!verifyByDownload || checkingCleanup)) {
      return existing;
    }
    if (busy) {
      throw StateError(
        'Wait for the current backup or cleanup check to finish.',
      );
    }
    final job = cleanup = CleanupCheck(
      pair,
      target,
      verifyByDownload: verifyByDownload,
    );
    job.result = _checkInBackground(job).then(
      (plan) {
        job.checked = job.total;
        job.ready = true;
        if (cleanup == job) _notify();
        return plan;
      },
      onError: (Object error, StackTrace stack) {
        job.failure = error;
        if (cleanup == job) _notify();
        Error.throwWithStackTrace(error, stack);
      },
    );
    _notify();
    return job;
  }

  Future<RemovalPlan> _checkInBackground(CleanupCheck job) async {
    final running = _checking = Completer<void>();
    bool service = false, iosTask = false;
    try {
      if (Platform.isAndroid && backgroundService is NativeSyncBackground) {
        try {
          if (await backgroundService.permission(request: true) &&
              cleanup == job) {
            await backgroundService.start((_) => clearCleanup(job));
            service = true;
            job.notification = BackupNotifications();
            job.notification!.checkingCleanup(0, job.total);
          }
        } on PlatformException {
          /* The check can still run while browsing. */
        }
      } else if (Platform.isIOS && access is NativeFolderAccess) {
        iosTask =
            await NativeFolderAccess.channel.invokeMethod<bool>(
              'beginCleanupCheck',
            ) ??
            false;
      }
      if (cleanup != job || _disposed) {
        throw const FormatException('Check cancelled.');
      }
      final result = await planRemovalOf(job.pair, job.target);
      if (cleanup != job || _disposed) {
        throw const FormatException('Check cancelled.');
      }
      return result;
    } finally {
      try {
        if (service) await backgroundService.stop();
        if (iosTask) {
          await NativeFolderAccess.channel.invokeMethod<void>(
            'endCleanupCheck',
          );
        }
      } finally {
        _checking = null;
        running.complete();
        _notify();
      }
    }
  }

  void clearCleanup(CleanupCheck job) {
    if (cleanup != job) return;
    cleanup = null;
    _notify();
  }

  final List<void Function()> _serverChangedListeners = [];
  final List<void Function()> _runEndedListeners = [];

  /// Calls [listener] after a run that uploaded or moved files, so the screens
  /// that show the server's files can reload. Returns a function that removes
  /// the listener.
  void Function() addServerChangedListener(void Function() listener) {
    _serverChangedListeners.add(listener);
    return () => _serverChangedListeners.remove(listener);
  }

  /// Calls [listener] whenever a run ends, which can change where photos stand.
  /// Returns a function that removes the listener.
  void Function() addRunEndedListener(void Function() listener) {
    _runEndedListeners.add(listener);
    return () => _runEndedListeners.remove(listener);
  }

  /// Runs the server-changed listeners, as after a run that changed the server.
  @visibleForTesting
  void notifyServerChanged() {
    for (final listener in List.of(_serverChangedListeners)) {
      listener();
    }
  }

  bool get loaded => _owner != null && _owner == _accountKey;

  bool get busy =>
      _trashing != null ||
      checkingCleanup ||
      _preparing != null ||
      activeId != null ||
      _batch != null ||
      results.values.any((state) => state['status'] == 'running');

  Future<List<DeviceFolder>> photoAlbums() => switch (access) {
    PhotoAlbumAccess source when ios => source.albums(),
    _ => throw UnsupportedError('Apple Photos albums are available on iOS.'),
  };

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() =>
      _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    final session = account();
    if (session == null) return;
    final generation = _sessionGeneration;
    if (_owner == syncAccount(session) && error == null) return;
    if (_owner != null && _owner != syncAccount(session)) {
      pairs = [];
      results.clear();
      _owner = null;
      statusPairId = null;
      error = null;
      phase = '';
      _notify();
    }
    var operation = 'read saved folder settings';
    try {
      final saved = await journal.pairs(syncAccount(session));
      if (_preparing == null &&
          (importBase != null || Platform.isAndroid || Platform.isIOS)) {
        try {
          await PreparedImport.recover(
            importBase,
            (id) async =>
                _preparingSource?.id == id || await journal.pair(id) != null,
          );
        } on Exception {
          /* Optional cleanup must not block backup setup. */
        }
      }
      if (syncAccount(session) != _accountKey ||
          _disposed ||
          generation != _sessionGeneration) {
        return;
      }
      _owner = _accountKey;
      pairs = saved;
      results.clear();
      operation = 'enable the backup account';
      await journal.enableAccount(syncAccount(session), true);
      for (final pair in pairs) {
        operation = 'read saved backup results';
        results[pair.id] = await journal.state(pair.id);
        if (PreparedImport.matches(pair) &&
            results[pair.id]?['status'] == 'success') {
          await _releaseImport(pair);
        }
        operation = 'register backup schedules';
        await _register(pair);
      }
      error = ios
          ? (await journal.state(SyncJournal.iosAlbumService))['error']
                as String?
          : null;
      if (results.values.any((s) => s['status'] == 'running')) {
        await refreshResults();
      }
      _scheduleRecovery();
      await _resumeCleanup();
      if (ios && _foreground) {
        _albumTimer ??= Timer.periodic(const Duration(minutes: 1), (_) {
          unawaited(checkAutomaticAlbums());
        });
        unawaited(checkAutomaticAlbums());
      }
    } on Object catch (e) {
      _owner = null;
      error = describeLoadError(e, operation: operation);
    }
    _notify();
  }

  String? get _accountKey => account() == null ? null : syncAccount(account()!);

  Future<void> add(
    String name,
    DeviceFolder folder,
    List<String> remote, {
    bool wifiOnly = true,
    bool removeAfterUpload = false,
    bool trustNameSize = false,
    SyncRules rules = const SyncRules.all(),
    int uploadConcurrency = FolderPair.defaultUploadConcurrency,
    FolderPair? replacing,
    BackupSchedule? schedule,
  }) async {
    if (busy) {
      throw StateError('Pause the current transfer before editing.');
    }
    final owner = _accountKey;
    if (owner == null || owner != _owner) throw StateError('Reconnect first.');
    if (replacing != null &&
        (replacing.account != owner ||
            !pairs.any((p) => p.id == replacing.id))) {
      throw StateError('This folder configuration is no longer available.');
    }
    validatePair(
      folder: folder,
      remote: remote,
      uploadConcurrency: uploadConcurrency,
      schedule: schedule,
      schedulerSupported: scheduler.supported,
      ios: ios,
      existing: pairs,
      replacing: replacing,
    );
    final samePair =
        replacing != null &&
        replacing.folder.identity == folder.identity &&
        replacing.folder.name == folder.name &&
        _key(replacing.remote) == _key(remote);
    final pair = FolderPair(
      id: samePair ? replacing.id : newBackupId(),
      account: owner,
      name: name.trim().isEmpty ? folder.name : name.trim(),
      folder: folder,
      remote: List.of(remote),
      removeAfterUpload:
          !mediaLibrary &&
          removeAfterUpload &&
          folder.kind != DeviceSourceKind.folder &&
          access is RemovableAccess,
      wifiOnly: wifiOnly,
      trustNameSize: trustNameSize,
      rules: rules,
      uploadConcurrency: uploadConcurrency,
      schedule: schedule,
      revision: newBackupId(),
      lastRun: samePair ? replacing.lastRun : null,
    );
    if (!await runLock.acquire(owner)) {
      throw StateError('A backup is running. Pause it and retry editing.');
    }
    try {
      try {
        await journal.save(pair, replacing: replacing);
      } on Object catch (e) {
        error =
            'Could not save backup settings (${e.runtimeType}). Retry saving.';
        statusPairId = null;
        _notify();
        throw CloudException(error!);
      }
      error = null;
      statusPairId = null;
      if (replacing != null) pairs.removeWhere((p) => p.id == replacing.id);
      pairs.add(pair);
      try {
        if (replacing?.schedule != null) {
          await scheduler.cancel(replacing!.id);
        }
        if (schedule != null &&
            android &&
            !await backgroundService.permission(request: true)) {
          throw const CloudException(
            'Allow notifications to enable scheduled backups.',
          );
        }
        await _register(pair);
      } on Object catch (e) {
        error =
            'Backup settings saved, but scheduling failed. '
            '${switch (e) {
              CloudException() => e.message,
              PlatformException() => e.message ?? 'Retry saving (${e.code}).',
              _ => 'Retry saving (${e.runtimeType}).',
            }}';
        _notify();
        throw BackupScheduleFailure(pair, error!);
      }
    } finally {
      await runLock.release(owner);
    }
    _notify();
  }

  /// Nextcloud Photos may derive a later date from the filename even when
  /// WebDAV kept the correct mtime. Only use a prepared date for the exact
  /// revision we uploaded, never for a replacement or a metadata-only match.
  Future<List<CloudFile>> restoreImportDates(
    Account session,
    List<CloudFile> files,
  ) async {
    if (_disposed || !loaded || syncAccount(session) != _owner) return files;
    final corrected = <String, CloudFile>{};
    try {
      for (final pair in List.of(pairs)) {
        if (!pair.directDestination ||
            !PreparedImport.matches(pair) ||
            pair.account != syncAccount(session)) {
          continue;
        }
        final candidates = files
            .where(
              (f) =>
                  f.captureDay == null &&
                  f.taken != null &&
                  f.modified != null &&
                  f.taken!.difference(f.modified!).inHours >= 24 &&
                  f.path.length == pair.remote.length + 1 &&
                  pathStartsWith(f.path, pair.remote),
            )
            .toList();
        if (candidates.isEmpty) continue;
        final receipts = await journal.receiptsFor(
          pair.id,
          candidates.map((f) => [f.name]),
        );
        final uncertain = await PreparedImport(
          pair.id,
          base: importBase,
        ).uncertainDates();
        for (final file in candidates) {
          final r = receipts[_key([file.name])];
          if (r == null ||
              r.target.length != 1 ||
              r.target.single != file.name ||
              uncertain.containsKey(file.name) ||
              r.size != file.size ||
              file.etag?.isNotEmpty != true) {
            continue;
          }
          final revision = r.targetVersion.split('|').first.replaceAll('"', '');
          if (revision != file.etag!.replaceAll('"', '')) continue;
          final millis = int.tryParse(r.version.split('|').last);
          if (millis == null ||
              millis ~/ 1000 != file.modified!.millisecondsSinceEpoch ~/ 1000) {
            continue;
          }
          corrected[file.key] = file.withCaptureDate(file.modified!, file.etag);
        }
      }
    } on Exception {
      // An unavailable local import journal must not block cloud browsing.
      return files;
    }
    return corrected.isEmpty
        ? files
        : [for (final f in files) corrected[f.key] ?? f];
  }

  /// Read-only comparison using one destination listing, including receipts
  /// for renamed files and copies recognized in an earlier run.
  Future<({int checked, List<String> rows, List<String> matching})>
  checkImportDates(FolderPair pair) async {
    final session = _sessionFor(pair);
    if (!pair.directDestination || !PreparedImport.matches(pair)) {
      throw const FormatException('Select a flat import.');
    }
    final source = PreparedImport(pair.id, base: importBase);
    final receipts = (await journal.importReceipts(
      pair.id,
    )).where((r) => !r.path.last.toLowerCase().endsWith('.xmp')).toList();
    final uncertain = await source.uncertainDates();
    final listing = await client.listFolder(session, pair.cloudRoot);
    _sessionFor(pair);
    final remote = {for (final file in listing.children) file.key: file};
    final rows = <String>[];
    final matching = <String>[];
    String day(DateTime? date) =>
        date?.toLocal().toIso8601String().substring(0, 10) ?? 'unknown';
    final today = day(DateTime.now());
    for (final receipt in receipts) {
      final name = receipt.path.last;
      final path = [...pair.cloudRoot, ...receipt.target];
      final file = remote[path.map(Uri.encodeComponent).join('/')];
      final millis = int.tryParse(receipt.version.split('|').last);
      if (millis == null) continue;
      final prepared = DateTime.fromMillisecondsSinceEpoch(millis);
      final reasons = [
        ?uncertain[name],
        if (file == null)
          'Not in destination listing'
        else ...[
          if (file.modified?.millisecondsSinceEpoch == null ||
              file.modified!.millisecondsSinceEpoch ~/ 1000 != millis ~/ 1000)
            'File modification time differs',
          if (day(file.timelineDate) != day(prepared))
            'Nextcloud Photos date differs',
          if (day(file.timelineDate) == today) 'Dated today on Nextcloud',
        ],
      ];
      (reasons.isEmpty ? matching : rows).add(
        '${receipt.target.join('/')}\tPrepared: ${day(prepared)} · WebDAV: ${day(file?.modified)} · Photos metadata: ${day(file?.taken)}\n${reasons.isEmpty ? 'Dates agree' : reasons.join(' · ')}',
      );
    }
    return (checked: receipts.length, rows: rows, matching: matching);
  }

  /// Prepare the complete import before publishing a rule. No server writes
  /// are made until the user accepts the standard backup preview.
  Future<FolderPair> prepareExport(
    ExportKind kind,
    List<String> paths, {
    required List<String> destination,
    bool wifiOnly = true,
    bool trustNameSize = false,
    SyncRules rules = const SyncRules.all(),
  }) async {
    checkSyncPath(destination);
    if (busy || !loaded) {
      throw StateError('Wait for the current backup to finish.');
    }
    if (paths.isEmpty) throw const FormatException('Select an export ZIP.');
    final owner = _owner!;
    final generation = _sessionGeneration;
    final done = _preparing = Completer<void>();
    final id = newBackupId();
    final prepared = _preparingSource = PreparedImport(id, base: importBase);
    var created = false;
    importStatus = 'Preparing ${kind.label} locally';
    importDone = importTotal = 0;
    _notify();
    try {
      final report = await prepared.prepare(kind, paths, (count, total) {
        if (_preparing != done || _disposed) return;
        _extractStarted ??= DateTime.now();
        importDone = count;
        importTotal = total;
        _notify();
      });
      created = true;
      if (cancellingImport) throw const FormatException('Import cancelled.');
      _preparingSource = null;
      if (_disposed ||
          generation != _sessionGeneration ||
          _accountKey != owner) {
        throw StateError('The account changed during import.');
      }
      final name =
          '${kind.label} ${DateTime.now().toIso8601String().substring(0, 10)}';
      final token = '${PreparedImport.prefix}$id';
      final pair = FolderPair(
        id: id,
        account: owner,
        name: name,
        folder: DeviceFolder(token, name, token),
        remote: List.unmodifiable(destination),
        directDestination: true,
        wifiOnly: wifiOnly,
        trustNameSize: trustNameSize,
        rules: rules,
        revision: newBackupId(),
      );
      final summary = [
        '${report.files} media files prepared locally',
        if (report.duplicates > 0)
          '${report.duplicates} identical album copies skipped',
        if (kind == ExportKind.snapchat) ...[
          if (report.memories == 0)
            'No Snapchat history records found. Select the ZIP containing json/memories_history.json or the JSON file together with all media ZIPs.'
          else if (report.datedMemories == 0)
            'Found ${report.memories} Snapchat records but none had readable capture dates.'
          else if (report.dates == 0)
            'Found ${report.datedMemories} dated Snapchat records, but none matched these files. Select the original ZIP parts from the same export.'
          else
            '${report.datedMemories} dated Snapchat history records found',
        ],
        '${report.dates} dates restored · ${report.locations} locations restored',
        '${report.datedToday} dated today before upload (including any export dates)',
        if (report.files > report.dates)
          '${report.files - report.dates} without a confirmed capture date use the export file date and may appear as recent',
        if (report.unmatched > 0)
          '${report.unmatched} without usable export metadata: original tags kept',
        if (report.companions > 0)
          mediaLibrary
              ? '${report.companions} files could not be tagged directly. XMP companions cannot be uploaded to this photo library.'
              : '${report.companions} XMP companions for formats that could not be tagged directly',
        if (report.malformed > 0)
          '${report.malformed} unreadable metadata files',
      ].join('\n');
      final state = <String, dynamic>{
        'importSummary': summary,
        'reviewDates': report.reviewDates,
      };
      await journal.save(pair);
      try {
        await journal.writeState(id, state);
        await File('${(await prepared.directory()).path}/.preparing').delete();
      } catch (_) {
        await journal.forget(id);
        rethrow;
      }
      pairs.add(pair);
      results[id] = state;
      return pair;
    } on Object {
      if (created) await prepared.clearStaging();
      rethrow;
    } finally {
      _preparingSource = null;
      _extractStarted = null;
      cancellingImport = false;
      _preparing = null;
      importStatus = null;
      done.complete();
      _notify();
    }
  }

  /// Saves a rule that uploads the photos and videos of a Takeout (or similar)
  /// export at [archivePath] into [remote] of the signed-in account. The export
  /// itself is never uploaded.
  Future<void> addArchive(
    String name,
    String archivePath, {
    List<String> remote = const ['Imports'],
  }) async {
    if (busy) {
      throw StateError('Pause the current transfer before importing.');
    }
    final owner = _accountKey;
    if (owner == null || owner != _owner) throw StateError('Reconnect first.');
    if (!archivePath.toLowerCase().endsWith('.zip')) {
      throw const CloudException('Choose a Takeout export (a .zip file).');
    }
    if (!await File(archivePath).exists()) {
      throw const CloudException('The export file could not be found.');
    }
    if (remote.isEmpty) {
      throw const CloudException('Choose a folder on the account first.');
    }
    final pair = FolderPair(
      id: newBackupId(),
      account: owner,
      name: name.trim().isEmpty ? 'Export' : name.trim(),
      folder: DeviceFolder('takeout', name, archivePath),
      remote: List.of(remote),
      wifiOnly: false,
      sourceArchive: archivePath,
      revision: newBackupId(),
    );
    if (!await runLock.acquire(owner)) {
      throw StateError('A backup is running. Pause it and retry.');
    }
    try {
      await journal.save(pair);
      pairs.add(pair);
    } finally {
      await runLock.release(owner);
    }
    _notify();
  }

  Future<void> forget(FolderPair pair) async {
    if (cleanup?.pair == pair) cleanup = null;
    await pauseAll();
    await journal.writeState(pair.id, {'cancel': true});
    if (!ios && pair.schedule != null) await scheduler.cancel(pair.id);
    if (!await runLock.acquire(pair.account)) {
      throw StateError(
        'Backup is stopping. Retry removing after its current file.',
      );
    }
    try {
      await journal.forget(pair.id);
    } finally {
      await runLock.release(pair.account);
    }
    pairs.removeWhere((value) => value.id == pair.id);
    results.remove(pair.id);
    if (PreparedImport.matches(pair)) {
      await PreparedImport(pair.id, base: importBase).clearStaging();
    }
    if (ios && pair.schedule != null) await scheduler.cancel(pair.id);
    _notify();
  }

  void setForeground(bool value) {
    _foreground = value;
    if (!value) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _albumTimer?.cancel();
      _albumTimer = null;
      if (_runner?.backgroundRequested != true) {
        if (_runner?.stopRequested == false && _batch == null) {
          _resumeOnReturn = pairs
              .where((pair) => pair.id == activeId)
              .firstOrNull;
        }
        _runner?.requestStop();
        _stopBatch = true;
      }
    } else {
      _scheduleRecovery();
      unawaited(_resumeOrRefresh());
      if (ios) {
        _albumTimer ??= Timer.periodic(const Duration(minutes: 1), (_) {
          unawaited(checkAutomaticAlbums());
        });
        unawaited(checkAutomaticAlbums());
      }
    }
  }

  /// A visible app may return before an in-flight check releases its lock.
  /// Only continue the same rule, and never override an explicit pause.
  Future<void> _resumeOrRefresh() async {
    final interrupted = _resumeOnReturn;
    if (interrupted == null) {
      await refreshResults();
      return;
    }
    await _running;
    if (_disposed || !_foreground || _resumeOnReturn != interrupted) return;
    _resumeOnReturn = null;
    if (results[interrupted.id]?['status'] == 'paused' &&
        interrupted.account == _accountKey &&
        pairs.any(
          (p) => p.id == interrupted.id && p.revision == interrupted.revision,
        )) {
      await run(interrupted);
    }
  }

  Future<void> checkAutomaticAlbums() => _automaticTask ??=
      _checkAutomaticAlbums().whenComplete(() => _automaticTask = null);

  Future<void> _checkAutomaticAlbums() async {
    if (!ios ||
        _disposed ||
        !_foreground ||
        busy ||
        _owner == null ||
        _owner != _accountKey) {
      return;
    }
    final generation = _sessionGeneration;
    try {
      for (final pair in List.of(pairs)) {
        if (_disposed || !_foreground || generation != _sessionGeneration) {
          break;
        }
        if (pair.folder.kind != DeviceSourceKind.photoAlbum ||
            pair.schedule == null) {
          continue;
        }
        final state = await journal.state(pair.id);
        if (_disposed ||
            !_foreground ||
            generation != _sessionGeneration ||
            !pairs.any((p) => p.id == pair.id && p.revision == pair.revision)) {
          break;
        }
        final slot = pair.dueSlot(state, DateTime.now());
        if (slot == null) continue;
        await run(pair);
        if (_disposed || generation != _sessionGeneration) break;
        if (error == null &&
            !_lastRunStopped &&
            results[pair.id]?['status'] == 'success') {
          await journal.writeState(pair.id, {
            'revision': pair.revision,
            'slot': slot,
          });
        }
        if (error == null &&
            !_lastRunStopped &&
            results[pair.id]?['status'] == 'success') {
          await journal.writeState(SyncJournal.iosAlbumService, {
            'error': null,
          });
        }
      }
    } on Object catch (e) {
      if (!_disposed && generation == _sessionGeneration) {
        error = 'Could not check automatic album backups (${e.runtimeType}).';
        _notify();
      }
    }
  }

  Future<void> _register(FolderPair pair) async {
    if (pair.schedule case final schedule?) {
      await scheduler.put(
        pair.id,
        pair.revision,
        schedule,
        wifiOnly: pair.wifiOnly,
      );
    }
  }

  Future<void> pause() async {
    requestPause();
    await _running;
    await _trashing?.future;
  }

  Future<void> runAll() {
    if (busy || _disposed) return Future<void>.value();
    _stopBatch = false;
    final selected = pairs.where((p) => !p.oneTime).toList();
    queuedIds.addAll(selected.map((pair) => pair.id));
    final generation = _sessionGeneration;
    final task = _batch = Future<void>(() async {
      try {
        for (final pair in selected) {
          if (_stopBatch || _disposed || generation != _sessionGeneration) {
            break;
          }
          queuedIds.remove(pair.id);
          try {
            await run(pair);
          } on Object catch (e) {
            results[pair.id] = {
              'status': 'error',
              'error': 'Could not finish backup (${e.runtimeType}). Retry.',
            };
            _notify();
          }
        }
      } finally {
        queuedIds.clear();
        _batch = null;
        _notify();
      }
    });
    _notify();
    return task;
  }

  Future<void> pauseAll() async {
    _stopBatch = true;
    queuedIds.clear();
    await pause();
    await _batch;
    for (final pair in List.of(pairs)) {
      if (waitingToRetry(pair)) await cancelRecovery(pair);
      if (results[pair.id]?['status'] == 'running') {
        await pauseScheduled(pair);
      }
    }
  }

  void requestPause() {
    _stopTrash = true;
    _resumeOnReturn = null;
    _runner?.requestStop();
  }

  Future<void> pauseScheduled(FolderPair pair) async {
    await journal.writeState(pair.id, {
      'cancel': true,
      'pausedUntil': pair.schedule
          ?.next(DateTime.now())
          .toUtc()
          .toIso8601String(),
    });
    await refreshResults();
  }

  bool _refreshingResults = false;
  Future<void> refreshResults() async {
    if (_refreshingResults || _disposed) return;
    _refreshingResults = true;
    final generation = _sessionGeneration;
    try {
      for (final pair in List.of(pairs)) {
        var state = await journal.state(pair.id);
        if (_disposed ||
            generation != _sessionGeneration ||
            pair.account != _accountKey) {
          return;
        }
        if (state['status'] == 'running' &&
            activeId != pair.id &&
            await runLock.acquire(pair.account)) {
          try {
            state = await journal.state(pair.id);
            // The worker may have finished between the first read and the lock.
            if (state['status'] == 'running') {
              await journal.writeState(pair.id, {
                'status': 'interrupted',
                'error':
                    'The previous backup was interrupted. Completed transfers are saved.',
              });
              state = await journal.state(pair.id);
            }
          } finally {
            await runLock.release(pair.account);
          }
        }
        final saved = await journal.pair(pair.id);
        if (_disposed ||
            generation != _sessionGeneration ||
            pair.account != _accountKey) {
          return;
        }
        if (activeId != pair.id) results[pair.id] = state;
        pair.lastRun = saved?.lastRun;
      }
      await _resumeCleanup();
      _notify();
    } on Exception catch (e) {
      error = 'Could not read backup results (${e.runtimeType}).';
      _notify();
    } finally {
      _refreshingResults = false;
    }
  }

  Future<void> disconnect() async {
    if (_disposed) return;
    cleanup = null;
    _foreground = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    _networkAttempts = 0;
    _albumTimer?.cancel();
    _albumTimer = null;
    _sessionGeneration++;
    await _checking?.future;
    await _preparing?.future;
    await _loading;
    final owner = _owner ?? _accountKey;
    if (owner != null) await journal.enableAccount(owner, false);
    await pauseAll();
    await _automaticTask;
    for (final pair
        in owner == null ? <FolderPair>[] : await journal.pairs(owner)) {
      await journal.writeState(pair.id, {'cancel': true});
      if (pair.schedule != null) await scheduler.cancel(pair.id);
    }
    pairs = [];
    results.clear();
    _owner = null;
    statusPairId = null;
    error = null;
    phase = '';
    _notify();
  }

  /// Deletes the account's backup records and any staged transfer files.
  /// Call after [disconnect], while the account is still known.
  Future<void> wipe() async {
    final owner = _owner ?? _accountKey;
    if (owner != null) {
      for (final pair in await journal.pairs(owner)) {
        if (PreparedImport.matches(pair)) {
          await PreparedImport(pair.id, base: importBase).clearStaging();
        }
      }
      await journal.clearAccount(owner);
    }
    await access.clearStaging();
  }

  /// Whether this phone can back up its whole photo library, and how much of
  /// it may be read; null where it cannot.
  Future<LibraryPermission?> libraryPermission() async {
    if (access case final LibraryAccess library) {
      return library.libraryPermission();
    }
    return null;
  }

  /// The phone folders that hold photos or videos, for choosing which to leave
  /// out of a whole-library backup; empty where that is not available.
  Future<List<LibraryFolder>> libraryFolders() async {
    if (access case final LibraryAccess library) {
      return library.libraryFolders();
    }
    return const [];
  }

  /// Offers the phone's whole photo and video library as a source, asking for
  /// access if needed. Throws when the user does not allow it.
  Future<DeviceFolder> chooseLibrary() async {
    final library = access;
    if (library is! LibraryAccess) {
      throw const FormatException(
        'Backing up the whole photo library is not available here.',
      );
    }
    final reader = library as LibraryAccess;
    var permission = await reader.libraryPermission();
    if (permission == LibraryPermission.denied) {
      permission = await reader.requestLibraryPermission();
    }
    if (permission == LibraryPermission.denied) {
      throw const FormatException(
        'Allow access to photos and videos to back up your whole library. '
        'You can change this in your phone\'s settings.',
      );
    }
    return DeviceFolder.library();
  }

  /// What backing up [pair] would do right now, without doing any of it.
  Future<BackupPreview> preview(FolderPair pair) async {
    final session = _signedInFor(pair.account);
    if (session == null) {
      throw StateError('Sign in to this account to preview its backup.');
    }
    return _idleRunner(access: _sourceAccess(pair)).preview(session, pair);
  }

  FolderAccess _sourceAccess(FolderPair pair) => PreparedImport.matches(pair)
      ? PreparedImport(pair.id, base: importBase, device: access)
      : access;

  /// Where each file [pair] covers stands, without doing anything: on the
  /// server, waiting, or failed.
  Future<List<FileMark>> marksOf(FolderPair pair) =>
      pair.sourceArchive != null || PreparedImport.matches(pair)
      ? Future.value(const [])
      : _idleRunner(access: _readAccess?.call()).marks(pair);

  /// A runner for reading what a backup would do, which takes no lock and
  /// starts nothing.
  SyncRunner _idleRunner({FolderAccess? access}) => SyncRunner(
    client: client,
    access: access ?? this.access,
    journal: journal,
    runLock: runLock,
    foreground: () => true,
    accountKey: () => _accountKey,
    onChanged: () {},
    signedInAccount: _signedInAccountFor,
  );

  /// Whether [pair]'s files can be removed from the phone from here: photos
  /// and videos, not arbitrary folders.
  bool canRemoveFromPhone(FolderPair pair) =>
      !mediaLibrary &&
      pair.sourceAccount == null &&
      pair.sourceArchive == null &&
      pair.targetAccount == pair.account &&
      pair.folder.kind != DeviceSourceKind.folder &&
      access is RemovableAccess;

  /// No filename-only links. A cloud asset can offer device removal only
  /// when its receipt, current source and destination all still agree.
  Future<({FolderPair pair, RemovalPlan plan})?> deviceCopy(
    CloudFile file,
  ) async {
    if (busy ||
        !loaded ||
        file.readOnly ||
        !file.isMedia ||
        file.pending ||
        file.isLive) {
      return null;
    }
    final candidates = pairs
        .where(
          (p) =>
              canRemoveFromPhone(p) && pathStartsWith(file.path, p.cloudRoot),
        )
        .toList();
    if (candidates.length != 1) return null;
    final pair = candidates.single;
    final receipt = await journal.uniqueSource(
      pair.id,
      file.path.sublist(pair.cloudRoot.length),
    );
    if (receipt == null || receipt.path.isEmpty) return null;
    final parent = receipt.path.sublist(0, receipt.path.length - 1);
    final entries = await access.list(pair.folder.token, parent);
    final entry = entries
        .where((e) => !e.directory && e.name == receipt.path.last)
        .singleOrNull;
    if (entry == null ||
        entry.id == null ||
        entries.where((e) => e.id == entry.id).length != 1) {
      return null;
    }
    final plan = await verify(
      client: client,
      journal: journal,
      session: _sessionFor(pair),
      pair: pair,
      target: RemovalTarget(pair.name, parent, 1, entry.size),
      files: [(path: receipt.path, entry: entry)],
    );
    if (plan.removable.length != 1 || busy || !pairs.contains(pair)) {
      return null;
    }
    return (pair: pair, plan: plan);
  }

  /// The signed-in account with [key], for a rule whose files come from it.
  Account? _signedInAccountFor(String key) => _signedInFor(key);

  /// The signed-in account that owns [key], or null if it is not signed in.
  Account? _signedInFor(String key) {
    final active = account();
    if (active != null && syncAccount(active) == key) return active;
    return signedInAccount?.call(key);
  }

  /// Whether a rule for the account [key] can run now: the account is signed in.
  bool canRunFor(FolderPair pair) => _signedInFor(pair.account) != null;

  Account _sessionFor(FolderPair pair) {
    final session = _signedInFor(pair.account);
    if (session == null) {
      throw StateError('Sign in to this account to change its backup.');
    }
    return session;
  }

  /// The albums or folders of [pair] that can be cleared.
  Future<List<RemovalTarget>> removalTargetsOf(FolderPair pair) {
    _sessionFor(pair);
    return removalTargets(_readAccess?.call() ?? access, pair);
  }

  /// Checks [target] against the server and says what may be removed. Changes
  /// nothing.
  Future<RemovalPlan> planRemovalOf(FolderPair pair, RemovalTarget target) {
    final job = cleanup;
    return planRemoval(
      verifyByDownload:
          job != null &&
          job.pair == pair &&
          job.target == target &&
          job.verifyByDownload,
      client: client,
      access: _readAccess?.call() ?? access,
      journal: journal,
      session: _sessionFor(pair),
      pair: pair,
      target: target,
      cancelled: () =>
          _disposed ||
          pair.account != _accountKey ||
          (job != null && cleanup != job),
      onProgress: (checked, total) {
        if (job == null || job != cleanup || job.target != target) return;
        job.checked = checked;
        job.total = total;
        job.notification?.checkingCleanup(checked, total);
        _notify();
      },
    );
  }

  /// Moves what [plan] allows to the phone's trash, a batch at a time, with the
  /// phone asking the user each time. The server is never touched.
  Future<RemovalResult> removeFromPhoneWith(
    FolderPair pair,
    RemovalPlan plan, {
    void Function(int removed, int total)? onProgress,
    bool Function()? shouldStop,
  }) async {
    if (busy) {
      throw StateError('Wait for the backup to finish before removing files.');
    }
    final remover = access;
    if (remover is! RemovableAccess) {
      throw UnsupportedError('Removing files is not available here.');
    }
    final generation = _sessionGeneration;
    if (!pairs.contains(pair) || !await runLock.acquire(pair.account)) {
      throw StateError(
        'Wait for the backup to finish and check the files again.',
      );
    }
    try {
      return await removeFromPhone(
        client: client,
        access: access,
        remover: remover as RemovableAccess,
        journal: journal,
        session: _sessionFor(pair),
        pair: pair,
        plan: plan,
        onProgress: onProgress,
        shouldStop: () =>
            _disposed ||
            generation != _sessionGeneration ||
            pair.account != _accountKey ||
            (shouldStop?.call() ?? false),
      );
    } finally {
      await runLock.release(pair.account);
    }
  }

  /// The files of [pair] that could not be backed up, with the reasons.
  Future<List<StoredFailure>> failures(FolderPair pair) =>
      journal.failures(pair.id);

  /// Forgets what was uploaded for [pair] and checks every file again. Files
  /// already on the server are recognised by their fingerprint and not uploaded
  /// twice; files missing from it are uploaded. For when the server folder was
  /// emptied or restored, since a backup trusts what it has recorded.
  Future<void> backUpAgain(FolderPair pair) async {
    if (pair.oneTime) return;
    await journal.resetReceipts(pair.id);
    await run(pair);
  }

  /// Gives every failed file of [pair] a fresh start and runs it again.
  Future<void> retryFailed(FolderPair pair) async {
    await journal.resetFailures(pair.id);
    await run(pair);
  }

  // Scheduled workers cannot present Android/iOS trash dialogs. Consume
  // their persisted upload receipts when the signed-in app is foregrounded.
  Future<void> _resumeCleanup() async {
    for (final pair in List.of(pairs)) {
      if (_disposed || !_foreground || busy || _running != null) return;
      await _cleanupAfterSuccess(pair);
    }
  }

  Future<void> _cleanupAfterSuccess(FolderPair pair) async {
    final state = results[pair.id];
    if (_disposed ||
        !_foreground ||
        _trashing != null ||
        !pair.removeAfterUpload ||
        !canRemoveFromPhone(pair) ||
        state?['status'] != 'success' ||
        (state?['pendingCleanup'] as int? ?? 0) == 0) {
      return;
    }
    final generation = _sessionGeneration;
    final task = _trashing = Completer<void>();
    trashingId = pair.id;
    _stopTrash = false;
    bool stopped() =>
        _stopTrash ||
        !_foreground ||
        _disposed ||
        generation != _sessionGeneration ||
        _accountKey != pair.account;
    _notify();
    var locked = false;
    try {
      locked = await runLock.acquire(pair.account);
      if (!locked || stopped()) return;
      final saved = await journal.pair(pair.id);
      final latest = await journal.state(pair.id);
      if (saved == null ||
          !saved.removeAfterUpload ||
          saved.revision != pair.revision ||
          latest['status'] != 'success' ||
          stopped()) {
        return;
      }
      final pending = await journal.cleanupCount(pair.id);
      String message;
      try {
        final outcome = await trashUploaded(
          client: client,
          access: access,
          journal: journal,
          session: _sessionFor(saved),
          pair: saved,
          stopped: stopped,
        );
        if (stopped() &&
            outcome.stopped &&
            !outcome.deviceDeclined &&
            !_stopTrash) {
          return;
        }
        final kept = pending - outcome.removed;
        message =
            '${outcome.removed} moved to device trash${kept > 0 ? ' · $kept kept on device' : ''}';
        // A declined device prompt is final; never prompt again for it.
        await journal.finishCleanup(pair.id);
        if (outcome.removed > 0 && _runner == null && !_disposed) {
          for (final listener in List.of(_runEndedListeners)) {
            listener();
          }
        }
      } on Object catch (e) {
        if (stopped()) return;
        message =
            'Upload complete. Device cleanup stopped: ${describeSyncError(e, phase: 'removing').message}';
      }
      final changes = {'pendingCleanup': 0, 'cleanupMessage': message};
      await journal.writeState(pair.id, changes);
      if (!_disposed && generation == _sessionGeneration) {
        results[pair.id]?.addAll(changes);
      }
    } finally {
      try {
        if (locked) await runLock.release(pair.account);
      } finally {
        trashingId = null;
        _trashing = null;
        task.complete();
        _notify();
      }
    }
  }

  Future<void> _releaseImport(FolderPair pair) async {
    try {
      await PreparedImport(pair.id, base: importBase).releaseMedia();
    } on FileSystemException {
      results[pair.id]?['releaseFailed'] = true;
    }
  }

  /// Runs one pair now, in the foreground.
  Future<void> run(FolderPair pair) async {
    if (pair.oneTime && results[pair.id]?['status'] == 'success') return;
    if (_running != null ||
        _trashing != null ||
        checkingCleanup ||
        _preparing != null ||
        _disposed ||
        !_foreground) {
      return;
    }
    final session = _signedInFor(pair.account);
    if (session == null) return;
    _resumeOnReturn = null;
    final runner = _runner = SyncRunner(
      client: client,
      access: _sourceAccess(pair),
      journal: journal,
      runLock: runLock,
      backgroundService: android ? backgroundService : null,
      notifications: access is NativeFolderAccess
          ? BackupNotifications()
          : null,
      foreground: () => _foreground,
      accountKey: () => _accountKey,
      onChanged: _notify,
      progress: progress,
      prepareExecution: prepareExecution,
      signedInAccount: _signedInAccountFor,
      onBackgroundPause: () => _stopBatch = true,
    );
    activeId = pair.id;
    statusPairId = pair.id;
    error = null;
    final finished = Completer<void>();
    _running = finished.future;
    _notify();
    try {
      final result = await runner.run(session, pair);
      if (result.state != null) {
        results[pair.id] = result.state!;
        if (PreparedImport.matches(pair) &&
            result.state!['status'] == 'success') {
          await _releaseImport(pair);
        }
        if (!runner.stopRequested) await _cleanupAfterSuccess(pair);
      } else if (runner.error != null) {
        results[pair.id] = {'status': 'error', 'error': runner.error};
      }
    } finally {
      error = runner.error;
      _lastRunStopped = runner.stopRequested;
      _runner = null;
      activeId = null;
      _running = null;
      if (results[pair.id]?['status'] == 'success') _networkAttempts = 0;
      _scheduleRecovery();
      finished.complete();
      _notify();
      if (!_disposed) {
        for (final listener in List.of(_runEndedListeners)) {
          listener();
        }
        if (progress.transferred + progress.moved > 0) notifyServerChanged();
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    _runner?.requestStop();
    _stopBatch = true;
    _albumTimer?.cancel();
    unawaited(
      (_running ?? Future<void>.value()).then((_) async {
        await _checking?.future;
        await _trashing?.future;
        await _preparing?.future;
        await _loading;
        await _automaticTask;
        await _batch;
        await journal.close();
      }, onError: (Object _, StackTrace _) => journal.close()),
    );
    super.dispose();
  }
}
