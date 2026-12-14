import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../../app/app_controller.dart';
import '../../core/ui/messages.dart';
import '../backup/platform/folder_access.dart';
import '../files/library_dialogs.dart';

/// Offers to upload files or create a folder in the folder being browsed.
Future<void> showAddFiles(BuildContext context, AppController c) async {
  final action = c.mediaLibrary
      ? 'photos'
      : await showModalBottomSheet<String>(
          context: context,
          showDragHandle: true,
          builder: (context) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (Platform.isAndroid || c.mediaLibrary)
                  ListTile(
                    leading: const Icon(Icons.photo_library_outlined),
                    title: const Text('Upload photos and videos'),
                    subtitle: const Text(
                      'Choose items without granting library access',
                    ),
                    onTap: () => Navigator.pop(context, 'photos'),
                  ),
                if (c.capabilities.files)
                  ListTile(
                    leading: const Icon(Icons.upload_file_outlined),
                    title: const Text('Upload files'),
                    subtitle: Text('Destination: /${c.directory.join('/')}'),
                    onTap: () => Navigator.pop(context, 'upload'),
                  ),
                if (c.capabilities.files)
                  ListTile(
                    leading: const Icon(Icons.create_new_folder_outlined),
                    title: const Text('New folder'),
                    onTap: () => Navigator.pop(context, 'folder'),
                  ),
              ],
            ),
          ),
        );
  if (!context.mounted || action == null) return;
  if (action == 'folder') {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const NameDialog(title: 'New folder'),
    );
    if (name != null) await c.createFolder(name);
    return;
  }
  final temporary = <File>[];
  try {
    final account = c.account;
    final destination = [...c.directory];
    if (action == 'photos' && Platform.isAndroid) {
      final photos = await NativeFolderAccess.channel.invokeListMethod<Map>(
        'pickPhotos',
      );
      if (photos != null) {
        for (final photo in photos) {
          temporary.add(File(photo['path'] as String));
        }
        if (photos.isEmpty || !context.mounted) return;
        if (c.account != account || !listEquals(c.directory, destination)) {
          throw const FormatException(
            'Destination changed. Select your photos again.',
          );
        }
        await c.uploadQueue([
          for (final (i, photo) in photos.indexed)
            (
              name: photo['name'] as String,
              length: temporary[i].length,
              open: () => temporary[i].openRead(),
            ),
        ]);
        return;
      }
    }
    final picked = await FilePicker.pickFiles(
      type: c.mediaLibrary ? FileType.media : FileType.any,
    );
    if (picked.isEmpty) return;
    if (c.account != account || !listEquals(c.directory, destination)) {
      throw const FormatException(
        'Destination changed. Select your files again.',
      );
    }
    await c.uploadQueue([
      for (final file in picked)
        (
          name: file.name,
          length: file.length,
          open: () => file.xFile.openRead(),
        ),
    ]);
  } catch (e) {
    if (context.mounted) showError(context, e);
  } finally {
    for (final copy in temporary) {
      try {
        await copy.delete();
      } on FileSystemException {
        /* Native staging expires on the next cleanup. */
      }
    }
  }
}
