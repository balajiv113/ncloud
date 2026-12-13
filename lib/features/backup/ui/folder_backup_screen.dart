import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../../../app/app_controller.dart';
import '../../../core/cloud/cloud_backend.dart';
import '../state/backup_controller.dart';
import '../platform/backup_notifications.dart';
import '../../../core/ui/messages.dart' show showError;
import '../engine/sync_errors.dart' show sourceNeedsReselect;
import 'backup_setup_screen.dart';
import 'backup_preview_sheet.dart';
import 'remove_from_phone_sheet.dart';
import 'backup_status.dart';
import 'failures_sheet.dart';

class FolderBackupScreen extends StatefulWidget {
  const FolderBackupScreen({super.key, required this.controller});
  final AppController controller;

  @override
  State<FolderBackupScreen> createState() => _FolderBackupScreenState();
}

class _FolderBackupScreenState extends State<FolderBackupScreen> {
  BackupController get sync => widget.controller.backup;
  bool _loading = true;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _refresh = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!_loading) unawaited(sync.refreshResults());
    });
  }

  Future<void> _load() async {
    await sync.load();
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  /// A copy of the export kept in the app's own storage. The picker's file is
  /// only valid for this session, so a rule that reads it later needs its own.
  Future<String> _keepExport(String picked) async {
    final dir = Directory(
      '${(await getApplicationSupportDirectory()).path}/takeout-exports',
    );
    await dir.create(recursive: true);
    final kept = File(
      '${dir.path}/${DateTime.now().millisecondsSinceEpoch}-'
      '${picked.split(RegExp(r'[/\\]')).last}',
    );
    await File(picked).copy(kept.path);
    return kept.path;
  }

  /// Lets the user choose a Takeout export and saves a rule that uploads its
  /// photos and videos. The export file itself is never uploaded.
  Future<void> _importExport() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['zip'],
    );
    final path = picked.isEmpty ? null : picked.first.path;
    if (path == null || !mounted) return;
    try {
      final kept = await _keepExport(path);
      await sync.addArchive(
        'Takeout ${DateTime.now().toIso8601String().substring(0, 10)}',
        kept,
      );
    } on Object catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e is CloudException ? e.message : '$e')),
      );
    }
  }

  Future<void> _edit([FolderPair? pair]) async {
    final created = await Navigator.of(context).push<FolderPair>(
      MaterialPageRoute(
        builder: (_) =>
            BackupSetupScreen(controller: widget.controller, pair: pair),
      ),
    );
    if (mounted && created != null && !sync.busy) {
      await _preview(created, start: true);
    }
  }

  /// The first backup shows what it is about to do and waits for a yes; later
  /// ones simply run.
  Future<void> _backUp(FolderPair pair, Map<String, dynamic>? state) {
    final neverRun = pair.lastRun == null && state?['status'] == null;
    return neverRun
        ? _preview(pair, start: true)
        : _start(() => sync.run(pair));
  }

  // Request permission from a user action, never from a scheduled worker.
  Future<void> _start(Future<void> Function() run) => _perform(() async {
    if (Platform.isIOS) await BackupNotifications().request();
    if (Platform.isAndroid) {
      await sync.backgroundService.permission(request: true);
    }
    if (mounted) await run();
  });

  /// Shows what a backup would do. With [start], saying yes runs it.
  Future<void> _preview(FolderPair pair, {required bool start}) async {
    final go = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) =>
          BackupPreviewSheet(sync: sync, pair: pair, canStart: start),
    );
    if (go == true && mounted) await _start(() => sync.run(pair));
  }

  /// Clears one album from the phone once its files are confirmed on the
  /// server.
  Future<void> _removeFromPhone(FolderPair pair) => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    isDismissible: false,
    enableDrag: false,
    builder: (_) => RemoveFromPhoneSheet(sync: sync, pair: pair),
  );

  Future<void> _backUpAgain(FolderPair pair) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Back up again?'),
        content: const Text(
          'Every file in this folder is checked again. Files already on your '
          'server are recognised and not uploaded twice; files missing from it '
          'are uploaded. Use this if the server folder was emptied or restored.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Back up again'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _start(() => sync.backUpAgain(pair));
    }
  }

  /// Removes a backup rule. Files already on the server stay where they are.
  Future<void> _deleteRule(FolderPair pair) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${pair.name}?'),
        content: const Text(
          'This removes the backup rule. Nothing is deleted from your phone or '
          'your server.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete rule'),
          ),
        ],
      ),
    );
    if (confirmed == true) await _perform(() => sync.forget(pair));
  }

  Future<void> _perform(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: sync,
    builder: (context, _) => Scaffold(
      appBar: AppBar(
        title: const Text('Backup'),
        actions: [
          IconButton(
            tooltip: 'Import a Takeout export',
            onPressed: _loading || sync.busy ? null : _importExport,
            icon: const Icon(Icons.archive_outlined),
          ),
          IconButton(
            tooltip: 'Add backup',
            onPressed: _loading || sync.busy ? null : () => _edit(),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_loading) const LinearProgressIndicator(),
          if (sync.error != null && sync.statusPairId == null) ...[
            Text(
              sync.error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            TextButton(
              onPressed: _loading
                  ? null
                  : () {
                      setState(() => _loading = true);
                      unawaited(_load());
                    },
              child: const Text('Retry'),
            ),
          ],
          if (sync.pairs.length > 1) ...[
            FilledButton(
              onPressed: _loading
                  ? null
                  : () => sync.busy
                        ? _perform(sync.pauseAll)
                        : _start(sync.runAll),
              child: Text(sync.busy ? 'Pause all' : 'Back up all'),
            ),
            const SizedBox(height: 12),
          ],
          for (final pair in sync.pairs) _card(pair),
          if (!_loading && sync.pairs.isEmpty && sync.error == null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 52),
              child: Column(
                children: [
                  Icon(
                    Icons.cloud_upload_outlined,
                    size: 62,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(height: 24),
                  Semantics(
                    header: true,
                    child: Text(
                      'Back up to Nextcloud',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    sync.ios
                        ? 'Choose a Photos album and where to save it. Originals stay on your phone.'
                        : 'Choose photos or a folder and where to save them. Originals stay on your device.',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                  const SizedBox(height: 24),
                  FilledButton.icon(
                    onPressed: () => _edit(),
                    icon: const Icon(Icons.add),
                    label: const Text('Add backup'),
                  ),
                ],
              ),
            ),
        ],
      ),
    ),
  );

  Widget _card(FolderPair pair) {
    final state = sync.results[pair.id];
    final active = sync.activeId == pair.id || state?['status'] == 'running';
    final failed = state?['status'] == 'error' || state?['status'] == 'partial';
    // A run in this app reports live numbers; one made by the background
    // worker is read from what it saved.
    final numbers = sync.activeId == pair.id
        ? BackupNumbers.fromProgress(sync.progress)
        : BackupNumbers.fromState(state);
    final schedule = pair.schedule;
    final checking = numbers.cloudChecked != null;
    final scheduleLabel = schedule == null
        ? 'Manual'
        : 'Daily, ${TimeOfDay(hour: schedule.hour, minute: schedule.minute).format(context)}';
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    pair.name,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Edit ${pair.name}',
                  onPressed: sync.busy || active ? null : () => _edit(pair),
                  icon: const Icon(Icons.edit_outlined, size: 18),
                ),
                PopupMenuButton<String>(
                  tooltip: 'More for ${pair.name}',
                  enabled: !sync.busy && !active,
                  onSelected: (choice) => switch (choice) {
                    'preview' => _preview(pair, start: false),
                    'remove' => _removeFromPhone(pair),
                    'delete' => _deleteRule(pair),
                    _ => _backUpAgain(pair),
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'preview',
                      child: Text('Preview what will be backed up'),
                    ),
                    const PopupMenuItem(
                      value: 'again',
                      child: Text('Back up again'),
                    ),
                    if (sync.canRemoveFromPhone(pair))
                      const PopupMenuItem(
                        value: 'remove',
                        child: Text('Remove from this phone…'),
                      ),
                    const PopupMenuItem(
                      value: 'delete',
                      child: Text('Delete backup rule'),
                    ),
                  ],
                ),
              ],
            ),
            Text(
              '${pair.folder.name} → /${pair.cloudRoot.join('/')}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '$scheduleLabel · ${active && checking
                        ? 'Checking cloud copies · ${numbers.progressLine}'
                        : active
                        ? 'Backing up'
                        : pairStatus(sync, pair)}'
                    '${schedule != null && sync.scheduler.notice != null ? ' · ${sync.scheduler.notice}' : ''}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: active
                      ? () => _perform(
                          sync.activeId == pair.id
                              ? sync.pause
                              : () => sync.pauseScheduled(pair),
                        )
                      : sync.busy
                      ? null
                      : () => _backUp(pair, state),
                  child: Text(
                    active
                        ? 'Pause'
                        : failed
                        ? 'Retry'
                        : 'Back up',
                  ),
                ),
              ],
            ),
            if (sync.activeId == pair.id && sync.progress.notificationsOff)
              const Text(
                'Notifications are off. Keep nCloud open or enable notifications in system settings.',
              ),
            if (active && checking) ...[
              LinearProgressIndicator(
                semanticsLabel: 'Cloud comparison',
                value: numbers.stageFraction,
              ),
              if (numbers.checking > 0)
                Text(
                  'Verifying ${numbers.checking} ${numbers.checking == 1 ? 'file' : 'files'}',
                ),
            ] else if (active)
              ..._progress(numbers),
            if (!active) ..._summary(pair, numbers),
            if (state?['error'] case final String message)
              Padding(
                padding: const EdgeInsets.only(bottom: 6, right: 8),
                child: Text(
                  message,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            if (sourceNeedsReselect(state?['errorCode'] as String?))
              TextButton(
                onPressed: sync.busy ? null : () => _edit(pair),
                child: const Text('Reselect source'),
              ),
          ],
        ),
      ),
    );
  }

  /// The bar, the count and what is being uploaded, while a backup runs.
  List<Widget> _progress(BackupNumbers numbers) => [
    Padding(
      padding: const EdgeInsets.only(right: 8, bottom: 2),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 12,
        children: [
          Text(
            [
              numbers.progressLine ??
                  (sync.phase.isEmpty ? 'Backing up' : sync.phase),
              ?numbers.percent,
            ].join(' · '),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (numbers.remaining case final left?)
            Text(
              formatRemaining(left),
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    ),
    Padding(
      padding: const EdgeInsets.only(right: 8, bottom: 6),
      child: LinearProgressIndicator(
        value: numbers.fraction,
        minHeight: 8,
        borderRadius: BorderRadius.circular(8),
        semanticsLabel: 'Overall backup progress',
      ),
    ),
    if (numbers.sizeLine case final line?)
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 4),
        child: Text(line, style: Theme.of(context).textTheme.bodySmall),
      ),
    if (numbers.stageLine case final line?)
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 4),
        child: Text(line, style: Theme.of(context).textTheme.labelMedium),
      ),
    for (final row in numbers.files.take(4))
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              row.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 2),
            LinearProgressIndicator(
              value: row.fraction,
              minHeight: 3,
              semanticsLabel: row.name,
            ),
            const SizedBox(height: 2),
            Text(row.detail, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    if (numbers.files.length > 4)
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 4),
        child: Text(
          '${numbers.files.length - 4} more in progress',
          style: Theme.of(context).textTheme.labelSmall,
        ),
      ),
    if (numbers.problems > 0)
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 4),
        child: Text(
          '${numbers.problemLine} so far',
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.error,
          ),
        ),
      ),
  ];

  /// How the last run ended: how much is backed up, and a way to see problems.
  List<Widget> _summary(FolderPair pair, BackupNumbers numbers) => [
    if (numbers.summaryLine case final line?)
      Padding(
        padding: const EdgeInsets.only(right: 8, bottom: 2),
        child: Text(line, style: Theme.of(context).textTheme.bodySmall),
      ),
    if (numbers.problemLine case final line?)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
            padding: EdgeInsets.zero,
            minimumSize: const Size(48, 48),
          ),
          onPressed: () => showModalBottomSheet<void>(
            context: context,
            showDragHandle: true,
            isScrollControlled: true,
            builder: (_) => FailuresSheet(sync: sync, pair: pair),
          ),
          icon: const Icon(Icons.error_outline, size: 16),
          label: Text('$line · see why'),
        ),
      ),
  ];
}
