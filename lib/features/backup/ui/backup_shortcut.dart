import 'package:material_ui/material_ui.dart';

import '../../../app/app_controller.dart';
import 'backup_status.dart';
import 'folder_backup_screen.dart';

/// Only this strip listens to transfer progress, not the entire photo grid.
class BackupShortcut extends StatelessWidget {
  const BackupShortcut({
    super.key,
    required this.controller,
    this.compact = false,
  });
  final AppController controller;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final sync = controller.backup;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        if (!sync.loaded && sync.error == null) return const SizedBox.shrink();
        final colors = Theme.of(context).colorScheme;
        final states = sync.results.values;
        final running = states
            .where((s) => s['status'] == 'running')
            .firstOrNull;
        final progress = sync.activeId != null
            ? BackupNumbers.fromProgress(sync.progress)
            : running == null
            ? null
            : BackupNumbers.fromState(running);
        final problem =
            sync.error != null ||
            states.any(
              (s) =>
                  s['status'] == 'partial' ||
                  s['status'] == 'error' ||
                  BackupNumbers.fromState(s).problems > 0,
            );
        final paused = states.any(
          (s) => s['status'] == 'paused' || s['status'] == 'interrupted',
        );
        final empty = sync.pairs.isEmpty;
        final offer = controller.offerBackup && empty && !problem;
        final checking =
            progress != null &&
            (sync.activeId != null ? sync.phase : running?['phase']) ==
                'Checking cloud copies';
        final checked = sync.activeId != null
            ? sync.progress.cloudChecked
            : running?['cloudChecked'] as int? ?? 0;
        final (icon, title) = switch (progress) {
          final p? when checking => (
            Icons.cloud_sync_outlined,
            'Checking ${formatCount(checked)} of ${formatCount(p.toUpload)}',
          ),
          final p? => (
            Icons.cloud_upload_outlined,
            ['Backing up', ?p.percent].join(' · '),
          ),
          _ when problem => (Icons.error_outline, 'Backup needs attention'),
          _ when paused => (Icons.pause_circle_outline, 'Backup paused'),
          _ when empty => (Icons.cloud_upload_outlined, 'Set up backup'),
          _
              when sync.pairs.every(
                (pair) => sync.results[pair.id]?['status'] == 'success',
              ) =>
            (Icons.cloud_done_outlined, 'Last backup completed'),
          _ => (Icons.cloud_outlined, 'Manage backups'),
        };
        void open() {
          controller.dismissBackupOffer();
          Navigator.push<void>(
            context,
            MaterialPageRoute(
              builder: (_) => FolderBackupScreen(controller: controller),
            ),
          );
        }

        if (compact) {
          return IconButton(
            tooltip: title,
            onPressed: open,
            icon: Stack(
              alignment: Alignment.center,
              children: [
                if (progress != null)
                  SizedBox.square(
                    dimension: 32,
                    child: ExcludeSemantics(
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        value: checking && progress.toUpload > 0
                            ? (checked / progress.toUpload).clamp(0, 1)
                            : progress.fraction,
                      ),
                    ),
                  ),
                Icon(
                  icon,
                  size: progress == null ? 24 : 18,
                  color: problem && progress == null
                      ? colors.error
                      : colors.primary,
                ),
              ],
            ),
          );
        }
        if (!offer && !problem && !paused) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Material(
            color: problem && progress == null
                ? colors.errorContainer
                : colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(20),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                ListTile(
                  leading: Icon(
                    icon,
                    color: problem && progress == null
                        ? colors.onErrorContainer
                        : colors.primary,
                  ),
                  title: Text(
                    title,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  subtitle: offer
                      ? const Text(
                          'Save photos and videos to Nextcloud. Originals stay on your phone.',
                        )
                      : progress?.progressLine == null
                      ? null
                      : Text('${progress!.progressLine} files'),
                  trailing: offer
                      ? IconButton(
                          tooltip: 'Maybe later',
                          onPressed: controller.dismissBackupOffer,
                          icon: const Icon(Icons.close),
                        )
                      : const Icon(Icons.chevron_right),
                  onTap: open,
                ),
                if (progress != null)
                  LinearProgressIndicator(
                    value: progress.fraction,
                    semanticsLabel: 'Backup progress',
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
