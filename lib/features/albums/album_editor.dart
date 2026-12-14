import 'package:material_ui/material_ui.dart';
import '../../app/app_controller.dart';
import '../../models.dart';
import '../../core/ui/messages.dart';
import '../files/library_dialogs.dart';

Future<bool> editAlbum(
  BuildContext context,
  AppController controller, [
  List<CloudFile> files = const [],
]) async {
  if (controller.busy || !controller.canEditAlbums) return false;
  final owner = controller.account;
  final albums = controller.nativeAlbums
      .where((a) => !a.shared && !a.automatic)
      .toList();
  final choice = files.isEmpty
      ? -1
      : await showModalBottomSheet<int>(
          context: context,
          showDragHandle: true,
          builder: (context) => SafeArea(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: albums.length + 1,
              itemBuilder: (context, i) => i == 0
                  ? ListTile(
                      leading: const Icon(Icons.add),
                      title: const Text('New album'),
                      onTap: () => Navigator.pop(context, -1),
                    )
                  : ListTile(
                      leading: const Icon(Icons.photo_album_outlined),
                      title: Text(albums[i - 1].name),
                      onTap: () => Navigator.pop(context, i - 1),
                    ),
            ),
          ),
        );
  if (choice == null || !context.mounted) return false;
  final name = choice < 0
      ? await showDialog<String>(
          context: context,
          builder: (_) => const NameDialog(title: 'New album'),
        )
      : null;
  if (!context.mounted ||
      (choice < 0 && name == null) ||
      !identical(owner, controller.account)) {
    return false;
  }
  try {
    await controller.saveToAlbum(
      name: name,
      album: choice < 0 ? null : albums[choice],
      files: files,
    );
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(files.isEmpty ? 'Album created' : 'Added to album'),
        ),
      );
    }
    return true;
  } catch (e) {
    if (context.mounted) showError(context, e);
    return false;
  }
}
