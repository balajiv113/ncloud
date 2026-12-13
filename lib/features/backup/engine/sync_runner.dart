import 'dart:async';

import '../../../core/cloud/cloud_backend.dart';
import '../../../models.dart';
import '../platform/folder_access.dart';
import '../platform/sync_background.dart';
import '../platform/backup_notifications.dart';
import 'dart:io';

import '../archive/archive_upload.dart';
import '../archive/prepared_import.dart';
import '../archive/takeout_archive.dart';
import 'account_download.dart';
import 'account_transfer.dart';
import 'adaptive_limit.dart';
import '../model/backup_route.dart';
import 'sync_engine.dart';
import '../platform/device_library.dart';
import 'backup_preview.dart';
import 'file_mark.dart';
import 'pair_policy.dart';
import 'sync_errors.dart';
import 'failure_policy.dart';
import '../state/sync_journal.dart';
import '../platform/sync_run_lock.dart';

/// How a run ended, with the pair's state as the journal last recorded it.
class SyncRunResult {
  const SyncRunResult(this.state);

  /// The journal's final state for the pair, or null when the run never got
  /// the account's lock and so recorded nothing.
  final Map<String, dynamic>? state;
}

/// One run of one folder pair, from start to finish.
///
/// It takes the account's run lock so only one backup runs at a time, records
/// progress and the final state in the journal, keeps Android's upload service
/// alive while it works, and turns any failure into a message for the user.
/// The sync itself is the [SyncEngine]'s job. Everything here is plain Dart, so
/// the foreground screen and the scheduled background runner use the same code.
class SyncRunner {
  SyncRunner({
    required this.client,
    required this.access,
    required this.journal,
    required this.runLock,
    this.backgroundService,
    required this.foreground,
    required this.accountKey,
    required this.onChanged,
    SyncProgress? progress,
    this.headless = false,
    this.prepareExecution,
    this.onBackgroundPause,
    this.notifications,
    this.signedInAccount,
  }) : progress = progress ?? SyncProgress();

  /// Finds a signed-in account by key, for rules whose files come from another
  /// account.
  final Account? Function(String key)? signedInAccount;

  final CloudBackend client;
  final FolderAccess access;
  final SyncJournal journal;
  final SyncRunLock runLock;

  /// Android's upload service, which keeps a foreground run alive in the
  /// background. Null where there is none, as on iOS and for headless runs.
  final SyncBackground? backgroundService;
  final BackupNotifications? notifications;

  /// Whether the app is in the foreground; a run stops when it is not, unless
  /// it is [headless] or Android's upload service keeps it alive.
  final bool Function() foreground;

  /// The sync account key the app is signed in as; a run stops if it changes.
  final String? Function() accountKey;
  final void Function() onChanged;

  /// A scheduled run without the app's UI.
  final bool headless;
  final Future<void> Function()? prepareExecution;

  /// Called when Android asks the upload service to pause.
  final void Function()? onBackgroundPause;

  final SyncProgress progress;

  /// Why the run did not complete, if it did not: a failure, or the reason the
  /// system gave for pausing. Null after a success or a user's pause.
  String? error;
  String? errorCode;

  bool _stop = false;
  bool _backgroundActive = false;
  bool _backgroundRequested = false;

  /// Whether Android's upload service was asked to keep this run going while
  /// the app is in the background.
  bool get backgroundRequested => _backgroundRequested;

  /// Whether a stop was requested, by the user, the system or a shutdown.
  bool get stopRequested => _stop;

  /// Asks the run to end after the file in progress.
  void requestStop() => _stop = true;

  void _check(FolderPair pair) {
    if (_stop ||
        (!foreground() && !_backgroundActive && !headless) ||
        accountKey() != pair.account) {
      throw SyncStopped();
    }
  }

  /// The whole-library backup leaves out folders another backup covers.
  Future<void> _skipCoveredFolders(FolderPair pair) async {
    if (access case final LibraryAccess library) {
      library.skipFolders(
        coveredFolders(pair, await journal.pairs(pair.account)),
      );
    }
  }

  /// Where each file a backup covers stands, under the same rules a run uses and
  /// without changing anything.
  Future<List<FileMark>> marks(FolderPair pair) async {
    await _skipCoveredFolders(pair);
    return SyncEngine(
      client: client,
      access: access,
      journal: journal,
      progress: SyncProgress(),
      check: _check,
      onChanged: () {},
    ).marks(pair);
  }

  /// What a run would do, worked out under the same rules and without changing
  /// anything. It takes no lock and starts no upload service.
  Future<BackupPreview> preview(Account session, FolderPair pair) async {
    if (routeOf(pair) == BackupRoute.archiveToAccount) {
      final media = TakeoutArchive.open(File(pair.sourceArchive!)).media();
      final dates = [for (final item in media) item.modified]..sort();
      return BackupPreview(
        found: media.length,
        alreadyBackedUp: 0,
        toUpload: media.length,
        bytes: media.fold(0, (sum, item) => sum + item.size),
        blocked: 0,
        folders: const [],
        oldest: dates.isEmpty ? null : dates.first,
        newest: dates.isEmpty ? null : dates.last,
      );
    }
    await _skipCoveredFolders(pair);
    return SyncEngine(
      client: client,
      access: access,
      journal: journal,
      progress: SyncProgress(),
      check: _check,
      onChanged: () {},
    ).preview(session, pair);
  }

  Future<SyncRunResult> run(Account session, FolderPair pair) async {
    progress.reset();
    String? backgroundReason;
    var locked = false;
    Map<String, dynamic>? state;
    try {
      try {
        locked = await runLock.acquire(pair.account);
        if (!locked) {
          throw StateError('Another manual or scheduled backup is running.');
        }
        progress.note('Backup started');
        await journal.writeState(pair.id, {
          ...progress.toJson(),
          'phase': 'Starting backup',
          'status': 'running',
          'manual': !headless && pair.schedule == null,
          'runRevision': pair.revision,
          'pausedUntil': null,
          'started': DateTime.now().toUtc().toIso8601String(),
          'finished': null,
          'error': null,
          'errorCode': null,
          'cancel': false,
        });
        await prepareExecution?.call();
        await _skipCoveredFolders(pair);
        final service = backgroundService;
        _backgroundRequested =
            !headless && service != null && await service.permission();
        if (!headless && service != null && !_backgroundRequested) {
          progress.note('Notifications off · keep the app open during backup');
          progress.notificationsOff = true;
        }
        if (_backgroundRequested) {
          await service!.start((reason) {
            backgroundReason = reason;
            _stop = true;
            onBackgroundPause?.call();
          });
          _backgroundActive = true;
        }
        _check(pair);
        final route = routeOf(pair);
        if (route == BackupRoute.accountToAccount) {
          await _transferAccountToAccount(session, pair);
        } else if (route == BackupRoute.accountToDevice) {
          await _downloadToDevice(pair);
        } else if (route == BackupRoute.archiveToAccount) {
          await _uploadArchive(session, pair);
        } else {
          if (access is PreparedImport && !pair.directDestination) {
            for (var depth = 1; depth <= pair.remote.length; depth++) {
              _check(pair);
              await client.ensureFolder(
                session,
                pair.remote.take(depth).toList(),
              );
            }
          }
          await SyncEngine(
            client: client,
            access: access,
            journal: journal,
            progress: progress,
            check: _check,
            onChanged: () {
              onChanged();
              notifications?.update(progress);
            },
            maxUploads: AdaptiveLimit.deviceMax,
            prefetch: 3,
          ).run(session, pair);
        }
        if (progress.connectionFailed) {
          throw const CloudException(
            'Connection interrupted. Completed transfers are saved.',
            retryable: true,
          );
        }
        pair.lastRun = DateTime.now();
        await journal.completed(pair.id, pair.lastRun!);
        progress.phase = progress.problems == 0
            ? pair.removeAfterUpload
                  ? 'Backup complete'
                  : 'Up to date · no files deleted'
            : 'Done · ${progress.problems} '
                  '${progress.problems == 1 ? 'file' : 'files'} could not be '
                  'backed up';
      } on SyncStopped {
        _stop = true;
        progress.phase = 'Paused · completed transfers are saved';
        error = backgroundReason;
      } on Object catch (e) {
        final described = describeSyncError(e, phase: progress.phase);
        errorCode = e is CloudException && e.statusCode == 401
            ? 'reconnect'
            : e is WifiUnavailable
            ? 'wifi'
            : classifyFailure(e) == FailureKind.transient
            ? 'network'
            : described.code;
        error = described.message;
        progress.phase = 'Needs attention';
      } finally {
        await _stopBackground();
        if (locked) {
          try {
            state = await _settle(pair);
            await notifications?.finish(progress, error: error, stopped: _stop);
          } finally {
            await runLock.release(pair.account);
          }
        }
      }
    } finally {
      _backgroundActive = _backgroundRequested = false;
    }
    return SyncRunResult(state);
  }

  /// Copies the source account's photos into the target account through the
  /// device. A source that is not signed in stops the run with a message.
  Future<void> _transferAccountToAccount(
    Account target,
    FolderPair pair,
  ) async {
    final source = signedInAccount?.call(pair.sourceAccount!);
    if (source == null) {
      throw StateError(
        'Sign in to the account this backup copies from before it can run.',
      );
    }
    progress.phase = 'Copying from another account';
    final result = await AccountTransfer(client: client).run(
      source: source,
      sourcePath: pair.remote,
      target: target,
      targetPath: pair.cloudRoot,
    );
    progress
      ..transferred = result.copied
      ..failed = result.failed;
  }

  /// Uploads the photos and videos of the rule's export into the target account.
  Future<void> _uploadArchive(Account target, FolderPair pair) async {
    progress.phase = 'Importing from the export';
    final archive = TakeoutArchive.open(File(pair.sourceArchive!));
    final result = await ArchiveUpload(
      client: client,
      archive: archive,
    ).run(target: target, targetPath: pair.cloudRoot);
    progress
      ..transferred = result.copied
      ..failed = result.failed;
  }

  /// Downloads the source account's photos into the device folder the rule
  /// picked. A source that is not signed in stops the run with a message.
  Future<void> _downloadToDevice(FolderPair pair) async {
    final source = signedInAccount?.call(pair.sourceAccount!);
    if (source == null) {
      throw StateError(
        'Sign in to the account this backup downloads from before it can run.',
      );
    }
    progress.phase = 'Downloading from the account';
    final result = await AccountDownload(client: client, access: access).run(
      source: source,
      sourcePath: pair.remote,
      token: pair.folder.token,
      devicePath: const [],
    );
    progress
      ..transferred = result.copied
      ..failed = result.failed;
  }

  Future<void> _stopBackground() async {
    if (!_backgroundActive) return;
    try {
      await backgroundService?.stop();
    } on Object catch (e) {
      error ??=
          'Could not stop the upload notification (${e.runtimeType}). '
          'Pause it from Android Settings if it remains visible.';
    }
  }

  /// Records how the run ended and reads the state back.
  Future<Map<String, dynamic>> _settle(FolderPair pair) async {
    progress.note(
      '${progress.transferred} uploaded · ${progress.alreadyBackedUp + progress.recognised + progress.moved} already saved · ${progress.problems} need attention',
    );
    // The reason a file could not be backed up, for the first line on screen.
    final firstFailure = progress.problems == 0
        ? null
        : (await journal.failures(pair.id, limit: 1)).firstOrNull?.message;
    await journal.writeState(pair.id, {
      'status': error != null
          ? 'error'
          : _stop
          ? 'paused'
          : progress.problems > 0
          ? 'partial'
          : 'success',
      'phase': progress.phase,
      if (_stop && !headless && foreground() && pair.schedule != null)
        'pausedUntil': pair.schedule!
            .next(DateTime.now())
            .toUtc()
            .toIso8601String(),
      'error': error,
      'errorCode': errorCode,
      'firstFailure': firstFailure,
      'cleanupMessage': null,
      if (pair.removeAfterUpload)
        'pendingCleanup': await journal.cleanupCount(pair.id),
      ...progress.toJson(),
      'finished': DateTime.now().toUtc().toIso8601String(),
    });
    return journal.state(pair.id);
  }
}
