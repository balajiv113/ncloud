import 'package:material_ui/material_ui.dart';
import '../../app/app_controller.dart';
import '../../diagnostics.dart';
import '../../models.dart';
import '../../core/ui/messages.dart';
import 'library_dialogs.dart';
import 'share_panel.dart';
import '../phone/phone_badge.dart';
import '../albums/album_editor.dart';
import '../backup/engine/phone_removal.dart';
import '../backup/model/folder_pair.dart';
import '../../shared/ui/folder_picker.dart';

Future<bool> confirmDelete(
  BuildContext context,
  List<CloudFile> files, {
  int skipped = 0,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          'Delete ${files.length == 1 ? files.single.name : '${files.length} items'}?',
        ),
        content: Text(
          '${skipped == 0 ? '' : '$skipped protected ${skipped == 1 ? 'item will' : 'items will'} be skipped.\n\n'}This deletes the originals from your server, including folder contents. Phone originals are kept. Backup may upload them again. Recovery depends on your server’s trash settings.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete from server'),
          ),
        ],
      ),
    ) ??
    false;

/// A local alternative is available only for an unambiguous verified receipt.
/// If the OS declines removal, a request for both copies stops there.
Future<bool> deleteAsset(
  BuildContext context,
  AppController c,
  CloudFile item,
) async {
  if (c.busy || item.readOnly) return false;
  final session = c.account;
  try {
    final file = await c.resolve(item);
    if (file.canDelete == false || file.readOnly) {
      throw const FormatException('This item is read-only.');
    }
    final sync = c.activeBackup;
    ({FolderPair pair, RemovalPlan plan})? link;
    if (sync != null && file.isMedia) {
      try {
        link = await sync.deviceCopy(file);
      } on Exception {
        /* Only offer cloud deletion without a verified link. */
      }
    }
    if (!context.mounted || !identical(session, c.account)) return false;
    if (link == null || sync == null) {
      return await confirmDelete(context, [file]) &&
          context.mounted &&
          identical(session, c.account) &&
          await c.organize([file], 'delete');
    }
    final action = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text('Where should ${file.name} be removed?'),
        content: Text(
          'This photo or video is on your phone and Nextcloud. If you keep the phone original, backup may upload it again.${sync.ios ? ' Removing it from Photos also affects devices using iCloud Photos.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Keep both'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'phone'),
            child: const Text('Remove from phone only'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'cloud'),
            child: const Text('Delete from Nextcloud only'),
          ),
          if (file.etag?.isNotEmpty == true && !file.etag!.startsWith('W/'))
            TextButton(
              onPressed: () => Navigator.pop(context, 'both'),
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              child: const Text('Delete both copies'),
            ),
        ],
      ),
    );
    if (action == null ||
        !context.mounted ||
        !identical(session, c.account) ||
        sync.busy) {
      return false;
    }
    if (action != 'cloud') {
      final result = await sync.removeFromPhoneWith(link.pair, link.plan);
      if (result.stopped || result.removed != 1) {
        throw FormatException(
          result.reason ??
              'Phone removal cancelled. Nextcloud was not changed.',
        );
      }
      await c.refreshPhone(force: true);
      if (action == 'phone') {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Removed from phone. Nextcloud copy kept.'),
            ),
          );
        }
        return false;
      }
    }
    if (!context.mounted || !identical(session, c.account)) return false;
    final deleted = await c.organize([file], 'delete');
    if (deleted) {
      await sync.journal.forgetCopy(
        link.pair.id,
        link.plan.removable.single.receipt,
      );
      await c.refreshPhone(force: true);
    }
    return deleted;
  } catch (e) {
    if (context.mounted) showError(context, e);
    return false;
  }
}

Future<void> fileActions(
  BuildContext context,
  AppController c,
  CloudFile file,
) async {
  final action = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    // The list is long; without this the sheet stops at about half the screen
    // and the last item, Delete, is out of sight.
    isScrollControlled: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(file.name, maxLines: 2),
              subtitle: Text(
                file.isDirectory ? 'Folder' : formatBytes(file.size),
              ),
            ),
            for (final (value, icon, label) in [
              if (!file.readOnly)
                (
                  'favorite',
                  file.favorite ? Icons.favorite : Icons.favorite_border,
                  file.favorite ? 'Remove favorite' : 'Add favorite',
                ),
              if (!file.readOnly && c.capabilities.sharing)
                ('link', Icons.link, 'Manage share links'),
              if (!file.readOnly && file.isMedia && c.canEditAlbums)
                ('album', Icons.add_photo_alternate_outlined, 'Add to album'),
              if (file.id != null && c.activeCloudAlbum != null)
                ('cover', Icons.image_outlined, 'Use as cover on this device'),
              if (!file.isDirectory)
                ('download', Icons.ios_share, 'Download original & share'),
              if (!file.isDirectory)
                ('offline', Icons.download_outlined, 'Save offline'),
              if (!file.readOnly && file.canRename != false)
                ('rename', Icons.edit_outlined, 'Rename'),
              if (!file.readOnly && file.canMove != false)
                ('move', Icons.drive_file_move_outlined, 'Move to folder'),
              if (!file.readOnly && c.capabilities.files)
                ('copy', Icons.copy_outlined, 'Copy to folder'),
              ('details', Icons.info_outline, 'Details'),
              if (!file.readOnly && file.canDelete != false)
                ('delete', Icons.delete_outline, 'Delete from server'),
            ])
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                onTap: () => Navigator.pop(context, value),
              ),
          ],
        ),
      ),
    ),
  );
  if (!context.mounted || action == null || c.busy) return;
  if (action == 'details' ||
      action == 'delete' ||
      ((action == 'move' || action == 'copy') && file.isDirectory)) {
    try {
      file = await c.resolve(file);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(errorMessage(e))));
      }
      return;
    }
  }
  if (!context.mounted) return;
  switch (action) {
    case 'album':
      await editAlbum(context, c, [file]);
    case 'cover':
      if (c.activeCloudAlbum case final album?) {
        c.preferences.setCover(album, file);
      }
    case 'offline':
      try {
        await c.saveOffline(file);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Saved for offline access')),
          );
        }
      } catch (e) {
        if (context.mounted) showError(context, e);
      }
    case 'favorite':
      await c.organize([file], 'favorite', favorite: !file.favorite);
    case 'link':
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => SharePanel(controller: c, file: file),
      );
    case 'download':
      await shareFile(context, c, file);
    case 'rename':
      final name = await showDialog<String>(
        context: context,
        builder: (_) => NameDialog(title: 'Rename', initial: file.name),
      );
      if (name != null && name != file.name) {
        await c.organize([file], 'rename', newName: name);
      }
    case 'move' || 'copy':
      final destination = await chooseFolder(
        context,
        loadFolders: c.folderContents,
        sources: [file],
      );
      if (destination != null) {
        await c.organize([file], action, destination: destination);
      }
    case 'delete':
      if (file.canDelete == false) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Your server does not allow deleting this file.'),
            ),
          );
        }
        return;
      }
      await deleteAsset(context, c, file);
    case 'details':
      await showFileDetails(context, c, file);
  }
}

Future<void> showFileDetails(
  BuildContext context,
  AppController c,
  CloudFile file,
) async {
  final local = file.onPhone;
  final offline = file.isDirectory || local != null
      ? null
      : await c.offlineCopy(file);
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(file.name, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 20),
            SelectableText(
              local == null
                  ? '/${file.path.join('/')}'
                  : 'On this phone · ${local.album}',
            ),
            const SizedBox(height: 12),
            Text(
              file.isDirectory
                  ? 'Folder'
                  : [
                      file.contentType,
                      if (file.size > 0) formatBytes(file.size),
                    ].where((v) => v.isNotEmpty).join(' · '),
            ),
            if (file.taken case final taken?)
              Text(
                'Captured ${MaterialLocalizations.of(context).formatFullDate(taken.toLocal())} · ${TimeOfDay.fromDateTime(taken.toLocal()).format(context)}',
              ),
            if (file.modified case final date? when local == null)
              Text(
                'Modified ${MaterialLocalizations.of(context).formatFullDate(date.toLocal())}',
              ),
            const SizedBox(height: 12),
            if (local != null)
              Text(PhoneBadge.labelOf(local.state))
            else if (!file.isDirectory)
              Text(
                offline == null
                    ? '${c.serviceName} · not saved offline'
                    : '${c.serviceName} · saved offline',
              ),
          ],
        ),
      ),
    ),
  );
}
