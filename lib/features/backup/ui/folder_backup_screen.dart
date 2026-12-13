import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import '../archive/export_metadata.dart';
import '../archive/prepared_import.dart';

import '../../../app/app_controller.dart';
import '../../account/login_screen.dart';
import '../../../app/browse_target.dart';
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
  const FolderBackupScreen({
    super.key,
    required this.controller,
    this.suggestedAlbum,
  });
  final AppController controller;
  final String? suggestedAlbum;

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
    final name = widget.suggestedAlbum;
    if (mounted &&
        name != null &&
        !sync.busy &&
        sync.error == null &&
        !sync.pairs.any(
          (p) =>
              p.folder.name == name ||
              p.folder.kind == DeviceSourceKind.library,
        )) {
      await _edit();
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _importExport() async {
    final kind = await showModalBottomSheet<ExportKind>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Import photos and videos',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              for (final source in ExportKind.values)
                ListTile(
                  leading: Icon(
                    source == ExportKind.googlePhotos
                        ? Icons.photo_library_outlined
                        : Icons.camera_alt_outlined,
                  ),
                  title: Text(source.label),
                  subtitle: Text(
                    source == ExportKind.googlePhotos
                        ? 'Choose your Google Takeout ZIP files together, including the JSON sidecars.'
                        : 'Select all original Memories ZIPs together, including the part with json/memories_history.json. You can also select the JSON alongside the ZIPs. Download links alone are not enough.',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(context, source),
                ),
              const Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  'Files are unpacked locally before you review the backup. Allow space for the extracted media. Capture dates and locations will be included when available. Removing the rule frees its prepared copies.',
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (kind == null || !mounted) return;
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: kind == ExportKind.snapchat
            ? const ['zip', 'json']
            : const ['zip'],
      );
      if (!mounted || picked.isEmpty) return;
      final paths = picked.map((file) => file.path).nonNulls.toList();
      if (paths.length != picked.length) {
        throw const FormatException(
          'Save these files on the phone before importing.',
        );
      }
      final options = await Navigator.of(context).push<ImportOptions>(
        MaterialPageRoute(
          builder: (_) => BackupSetupScreen(
            controller: widget.controller,
            importKind: kind,
          ),
        ),
      );
      if (!mounted || options == null) return;
      final pair = await sync.prepareExport(
        kind,
        paths,
        destination: options.destination,
        wifiOnly: options.wifiOnly,
        trustNameSize: options.trustNameSize,
        rules: options.rules,
      );
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        await _preview(pair, start: true);
      }
    } on Object catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _edit([FolderPair? pair]) async {
    final created = await Navigator.of(context).push<FolderPair>(
      MaterialPageRoute(
        builder: (_) => BackupSetupScreen(
          controller: widget.controller,
          pair: pair,
          suggestedAlbum: pair == null ? widget.suggestedAlbum : null,
        ),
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

  Future<void> _start(Future<void> Function() run) => _perform(() async {
    if (Platform.isIOS) await BackupNotifications().request();
    if (Platform.isAndroid) {
      await sync.backgroundService.permission(request: true);
    }
    if (mounted) await run();
  });

  Future<void> _checkDates(FolderPair pair) async {
    final report = sync.checkImportDates(pair);
    var query = '';
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .72,
            child: FutureBuilder(
              future: report,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return const Center(
                    child: Text(
                      'Could not check dates. Check your connection and try again.',
                    ),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final result = snapshot.data!;
                return StatefulBuilder(
                  builder: (_, update) {
                    final visible = query.isEmpty
                        ? result.rows
                        : result.rows
                              .followedBy(result.matching)
                              .where(
                                (row) => row
                                    .split('\t')
                                    .first
                                    .toLowerCase()
                                    .contains(query),
                              )
                              .toList();
                    return Column(
                      children: [
                        ListTile(
                          title: Text(
                            '${formatCount(result.checked)} import records checked',
                          ),
                          subtitle: Text(
                            result.checked == 0
                                ? 'No uploaded files recorded yet.'
                                : result.rows.isEmpty
                                ? 'No date differences or files dated today found.'
                                : '${formatCount(result.rows.length)} to review · Times shown as local dates. The Memories index may use a different date.',
                          ),
                        ),
                        if (result.checked > 0)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: TextField(
                              decoration: const InputDecoration(
                                hintText: 'Search all uploaded filenames',
                                prefixIcon: Icon(Icons.search),
                              ),
                              onChanged: (value) => update(
                                () => query = value.trim().toLowerCase(),
                              ),
                            ),
                          ),
                        Expanded(
                          child: query.isNotEmpty && visible.isEmpty
                              ? const Center(
                                  child: Text('No matching uploaded file'),
                                )
                              : ListView.builder(
                                  itemCount: visible.length,
                                  itemBuilder: (_, i) {
                                    final parts = visible[i].split('\t');
                                    return ListTile(
                                      title: Text(parts.first),
                                      subtitle: Text(parts.last),
                                    );
                                  },
                                ),
                        ),
                      ],
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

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
        content: Text(
          PreparedImport.matches(pair)
              ? 'Remove the import rule and its prepared local copies? Your original ZIP and Nextcloud files are kept.'
              : 'This removes the backup rule. Nothing is deleted from your phone or your server.',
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
            tooltip: 'Import photos and videos',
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
          if (sync.importStatus case final status?)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(status),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      semanticsLabel: 'Preparing import',
                      value: sync.importTotal == 0
                          ? null
                          : sync.importDone / sync.importTotal,
                    ),
                    if (sync.importTotal > 0)
                      Text(
                        '${formatCount(sync.importDone)} of ${formatCount(sync.importTotal)} files',
                      ),
                    const Text(
                      'You can browse while this finishes. Nothing has been uploaded yet.',
                    ),
                  ],
                ),
              ),
            ),
          if (sync.cleanup case final job?)
            Card(
              child: ListTile(
                leading: const Icon(Icons.cleaning_services_outlined),
                title: Text(
                  job.ready
                      ? 'Review cleanup · ${job.target.name}'
                      : job.failure != null
                      ? 'Cleanup check failed'
                      : 'Checking ${job.target.name}',
                ),
                subtitle: Text(
                  job.failure != null
                      ? 'Tap to review'
                      : '${formatCount(job.checked)} of ${formatCount(job.total)} checked',
                ),
                onTap: () => _removeFromPhone(job.pair),
                trailing: IconButton(
                  tooltip: job.ready || job.failure != null
                      ? 'Dismiss'
                      : 'Cancel check',
                  icon: const Icon(Icons.close),
                  onPressed: () => sync.clearCleanup(job),
                ),
              ),
            ),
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
          if (sync.pairs.length > 1 &&
              sync.importStatus == null &&
              !sync.checkingCleanup) ...[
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
          if (!_loading &&
              sync.pairs.isEmpty &&
              sync.error == null &&
              !sync.busy)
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
    final live = sync.activeId == pair.id;
    final active = live || state?['status'] == 'running';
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
    final phase = live ? sync.phase : state?['phase'] as String? ?? '';
    final lastChange = live
        ? sync.progress.lastChange
        : DateTime.tryParse('${state?['lastChange']}');
    final slow =
        active &&
        lastChange != null &&
        DateTime.now().difference(lastChange).inSeconds >= 45;
    final retrying = live
        ? sync.progress.retrying
        : state?['retrying'] as int? ?? 0;
    final status = !active
        ? pairStatus(sync, pair)
        : checking
        ? 'Checking cloud copies'
        : phase.isEmpty || phase == 'Uploading'
        ? 'Backing up'
        : phase;
    final activity = live
        ? sync.progress.activity
        : (state?['activity'] as List? ?? const []);
    final history = state?['history'] as List? ?? const [];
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
                if (!PreparedImport.matches(pair) && pair.sourceArchive == null)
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
                    'dates' => _checkDates(pair),
                    'remove' => _removeFromPhone(pair),
                    'delete' => _deleteRule(pair),
                    _ => _backUpAgain(pair),
                  },
                  itemBuilder: (_) => [
                    if (pair.directDestination && PreparedImport.matches(pair))
                      const PopupMenuItem(
                        value: 'dates',
                        child: Text('Check uploaded dates'),
                      ),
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
            if (state?['importSummary'] case final String summary
                when !active && pair.lastRun == null)
              Text(summary),
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      '$scheduleLabel · $status'
                      '${schedule != null && sync.scheduler.notice != null ? ' · ${sync.scheduler.notice}' : ''}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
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
            if (active && checking) ...[
              Text('${numbers.progressLine ?? 'Checking'} checked'),
              LinearProgressIndicator(
                semanticsLabel: 'Cloud comparison',
                value: numbers.stageFraction,
              ),
            ] else if (active)
              ..._progress(numbers),
            if (active && retrying > 0)
              const Text('Connection interrupted. Retrying automatically…')
            else if (slow)
              Text(
                numbers.copying > 0
                    ? 'Waiting for the original on your phone. It may need to download first.'
                    : 'Still waiting for a response. Completed work is saved.',
              ),
            if (live && sync.progress.notificationsOff)
              const Text(
                'Notifications are off. Keep nCloud open or enable notifications in system settings.',
              ),
            if (active && numbers.toUpload > 0)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  '${formatCount((numbers.backedUp - numbers.transferred).clamp(0, numbers.found))} already saved · ${formatCount(numbers.transferred)} uploaded · ${formatCount(numbers.unfinished)} remaining',
                ),
              ),
            if (!active) ..._summary(pair, numbers),
            if (pair.removeAfterUpload)
              Text(
                sync.trashingId == pair.id
                    ? 'Verifying uploads and removing device copies…'
                    : state?['cleanupMessage'] as String? ??
                          'Remove from device after upload is on',
              ),
            if (!active && sync.waitingToRetry(pair))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Automatic retry pending'),
                subtitle: const Text('Keep nCloud open to resume.'),
                trailing: TextButton(
                  onPressed: () => _perform(() => sync.cancelRecovery(pair)),
                  child: const Text('Pause'),
                ),
              ),
            if (!active && state?['status'] == 'success')
              Wrap(
                children: [
                  TextButton.icon(
                    icon: const Icon(Icons.folder_outlined),
                    label: const Text('Open in Drive'),
                    onPressed: () {
                      widget.controller.open(DriveTarget(pair.cloudRoot));
                      Navigator.of(context).popUntil((route) => route.isFirst);
                    },
                  ),
                  if (sync.canRemoveFromPhone(pair))
                    TextButton.icon(
                      icon: const Icon(Icons.phone_android),
                      label: const Text('Free up space'),
                      onPressed: sync.busy
                          ? null
                          : () => _removeFromPhone(pair),
                    ),
                ],
              ),
            if (active || activity.isNotEmpty || history.isNotEmpty)
              ExpansionTile(
                key: PageStorageKey('activity-${pair.id}'),
                tilePadding: EdgeInsets.zero,
                title: const Text('View activity'),
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (active) ..._files(numbers),
                  for (final event in [
                    ...activity.reversed,
                    ...history,
                  ].whereType<Map>())
                    if (DateTime.tryParse('${event['at']}')?.toLocal()
                        case final at?)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          '${MaterialLocalizations.of(context).formatShortDate(at)} · ${TimeOfDay.fromDateTime(at).format(context)}  ${event['message']}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                ],
              ),
            if (!active && state?['errorCode'] == 'reconnect')
              TextButton(
                onPressed: () => reconnect(context, widget.controller),
                child: const Text('Reconnect Nextcloud'),
              ),
            if (state?['error'] case final String message when !live)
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
              numbers.progressLine ?? 'Preparing…',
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
    if (numbers.problems > 0)
      Text(
        '${numbers.problemLine} so far',
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
  ];

  List<Widget> _files(BackupNumbers numbers) => [
    for (final row in numbers.files)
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
