import 'package:material_ui/material_ui.dart';

import '../archive/prepared_import.dart';
import '../engine/backup_preview.dart';
import '../engine/sync_errors.dart';
import '../state/backup_controller.dart';
import 'backup_status.dart';

/// A sheet that shows what a backup would do, worked out without doing any of
/// it, and lets the user start it. It closes with true when they do.
class BackupPreviewSheet extends StatefulWidget {
  const BackupPreviewSheet({
    super.key,
    required this.sync,
    required this.pair,
    this.canStart = true,
  });

  final BackupController sync;
  final FolderPair pair;

  /// False when the sheet is only for looking, such as from the menu.
  final bool canStart;

  @override
  State<BackupPreviewSheet> createState() => _BackupPreviewSheetState();
}

class _BackupPreviewSheetState extends State<BackupPreviewSheet> {
  late final Future<BackupPreview> _preview = widget.sync.preview(widget.pair);

  /// About how long the upload would take on a 20 megabit connection.
  static String _estimate(int bytes) {
    final seconds = bytes / (20 * 1000 * 1000 / 8);
    return formatRemaining(
      Duration(seconds: seconds.round()),
    ).replaceAll(' left', '');
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      ),
      child: FutureBuilder<BackupPreview>(
        future: _preview,
        builder: (context, snapshot) {
          final theme = Theme.of(context);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text(
                  widget.pair.oneTime
                      ? 'Import ${widget.pair.name}'
                      : 'Back up ${widget.pair.name}',
                  style: theme.textTheme.titleLarge,
                ),
              ),
              if (snapshot.hasError)
                _Message(
                  describeSyncError(snapshot.error!, phase: 'reading').message,
                  error: true,
                )
              else if (!snapshot.hasData)
                const Padding(
                  padding: EdgeInsets.fromLTRB(24, 12, 24, 24),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 12),
                      Expanded(
                        child: Text('Looking at what is on your phone…'),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: _Body(
                    sync: widget.sync,
                    preview: snapshot.data!,
                    pair: widget.pair,
                    importSummary:
                        widget.sync.results[widget.pair.id]?['importSummary']
                            as String?,
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        child: Text(widget.canStart ? 'Not now' : 'Close'),
                      ),
                    ),
                    if (widget.canStart) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          onPressed: snapshot.hasData && !snapshot.data!.isEmpty
                              ? () => Navigator.of(context).pop(true)
                              : null,
                          child: Text(
                            snapshot.hasData && snapshot.data!.isEmpty
                                ? (widget.pair.oneTime
                                      ? 'Nothing to import'
                                      : 'Nothing to back up')
                                : (widget.pair.oneTime
                                      ? 'Start import'
                                      : 'Start backup'),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.error = false});

  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
    child: Text(
      text,
      style: TextStyle(
        color: error ? Theme.of(context).colorScheme.error : null,
      ),
    ),
  );
}

class _Body extends StatelessWidget {
  const _Body({
    required this.preview,
    required this.pair,
    required this.sync,
    this.importSummary,
  });
  final BackupController sync;
  final String? importSummary;

  final BackupPreview preview;
  final FolderPair pair;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dates = MaterialLocalizations.of(context);
    final p = preview;
    final count = sync.results[pair.id]?['reviewDates'] as int? ?? 0;
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      children: [
        if (importSummary != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(importSummary!),
          ),
        if (count > 0 && PreparedImport.matches(pair))
          TextButton.icon(
            icon: const Icon(Icons.event_note_outlined),
            label: Text('Review dates for ${formatCount(count)} files'),
            onPressed: () {
              final rows = PreparedImport(
                pair.id,
                base: sync.importBase,
              ).dateReview();
              showModalBottomSheet<void>(
                context: context,
                showDragHandle: true,
                builder: (_) => SafeArea(
                  child: FutureBuilder<List<String>>(
                    future: rows,
                    builder: (_, snapshot) {
                      if (snapshot.hasError) {
                        return const Text(
                          'Could not read the local date report.',
                        );
                      }
                      if (!snapshot.hasData) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      return ListView.builder(
                        itemCount: snapshot.data!.length,
                        itemBuilder: (_, i) {
                          final parts = snapshot.data![i].split('\t');
                          return ListTile(
                            title: Text(parts.first),
                            subtitle: Text(parts.last),
                          );
                        },
                      );
                    },
                  ),
                ),
              );
            },
          ),
        if (p.destinationExists == true && !p.isEmpty) ...[
          Semantics(
            header: true,
            child: Text(
              'Existing folder found',
              style: theme.textTheme.titleMedium,
            ),
          ),
          const Text(
            'We’ll check Nextcloud for matching files first. The number to upload may be lower.',
          ),
          const SizedBox(height: 12),
        ],
        if (p.isEmpty) ...[
          Text(
            p.blocked > 0
                ? 'Some files need attention.'
                : p.found == 0
                ? 'There is nothing to back up yet.'
                : 'Everything is already backed up.',
            style: theme.textTheme.headlineSmall,
          ),
          if (p.found > 0 && p.blocked == 0)
            Text(
              '${formatCount(p.alreadyBackedUp)} files, all on your server.',
            ),
        ] else ...[
          Text(
            '${formatCount(p.toUpload)} ${p.toUpload == 1 ? 'file' : 'files'}'
            '${p.bytes > 0 ? ' · ${formatSize(p.bytes)}' : ''}',
            style: theme.textTheme.headlineSmall,
          ),
          if (p.bytes > 0)
            Text(
              'Estimated time at 20 Mbps: ${_BackupPreviewSheetState._estimate(p.bytes)}.',
              style: theme.textTheme.bodySmall,
            ),
        ],
        const SizedBox(height: 12),
        _Line(
          Icons.cloud_done_outlined,
          '${formatCount(p.alreadyBackedUp)} already backed up',
          show: p.alreadyBackedUp > 0 && !p.isEmpty,
        ),
        _Line(
          Icons.error_outline,
          '${formatCount(p.blocked)} ${p.blocked == 1 ? 'file keeps' : 'files keep'} '
          'failing and will be left alone until you try again',
          show: p.blocked > 0,
        ),
        _Line(
          Icons.folder_outlined,
          sync.mediaLibrary
              ? 'Goes to your ${sync.serviceName} library'
              : p.destinationExists == false
              ? '/${pair.cloudRoot.join('/')} will be created on your server'
              : 'Goes to /${pair.cloudRoot.join('/')} on your server',
          show: !p.isEmpty,
        ),
        if (p.oldest != null && p.newest != null && !p.isEmpty)
          _Line(
            Icons.date_range_outlined,
            'Files from ${dates.formatMonthYear(p.oldest!)} to '
            '${dates.formatMonthYear(p.newest!)}',
          ),
        if (p.folders.length > 1) ...[
          const SizedBox(height: 12),
          Text('Biggest folders', style: theme.textTheme.titleSmall),
          for (final folder in p.folders.take(8))
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(
                folder.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text(
                '${formatCount(folder.files)} · ${formatSize(folder.bytes)}',
              ),
            ),
          if (p.folders.length > 8)
            Text(
              '…and ${p.folders.length - 8} more folders',
              style: theme.textTheme.bodySmall,
            ),
        ],
        if (!p.isEmpty) ...[
          const SizedBox(height: 12),
          Text(
            sync.mediaLibrary
                ? 'Existing media is skipped by content. Device originals are kept. The server may take time to index uploads.'
                : pair.removeAfterUpload
                ? 'Remove from device after upload is on. Newly uploaded originals go to device trash after verification. Files already on Nextcloud stay on your phone.'
                : 'Matching copies are skipped. Nothing is deleted from your phone or Nextcloud.',
            style: theme.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 8),
      ],
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.icon, this.text, {this.show = true});

  final IconData icon;
  final String text;
  final bool show;

  @override
  Widget build(BuildContext context) => show
      ? Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                icon,
                size: 18,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(text)),
            ],
          ),
        )
      : const SizedBox.shrink();
}
