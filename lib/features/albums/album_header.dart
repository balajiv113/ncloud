import 'package:material_ui/material_ui.dart';

import '../../app/shell/library_scope.dart';
import '../../app/browse_target.dart';
import '../../models.dart';
import '../../app/shell/library_view.dart';
import '../files/file_actions.dart';
import 'album_context.dart';
import 'subfolder_paths.dart';

/// The header of an opened Smart album or shared folder: its item count, folder
/// actions and the sub-folders it can be narrowed to.
class AlbumHeader extends StatelessWidget {
  const AlbumHeader({super.key, required this.scope});

  final LibraryScope scope;

  @override
  Widget build(BuildContext context) {
    final c = scope.controller;
    final view = scope.view;
    final narrowed =
        view.subfolder != null ||
        view.query.isNotEmpty ||
        view.filter != MediaFilter.all;
    if (!narrowed && c.indexedDays.isNotEmpty) {
      return _header(
        context,
        c.indexedDays.fold<int>(0, (sum, day) => sum + day.count),
      );
    }
    int count(List<CloudFile> files) => narrowed
        ? filteredFiles(
            files,
            query: view.query,
            subfolder: view.subfolder,
            filter: view.filter,
            drive: false,
            collection: false,
          ).length
        : files.where((f) => f.isMedia).length;
    if (!c.hasMore || c.loading || c.target is PhoneAlbumTarget) {
      return _header(context, count(c.timelineItems), partial: c.hasMore);
    }
    return FutureBuilder<List<CloudFile>?>(
      key: ValueKey(c.target),
      future: c.albumSnapshot(),
      builder: (_, snapshot) {
        final files = snapshot.connectionState == ConnectionState.done
            ? snapshot.data
            : null;
        if (files == null) {
          return _header(context, count(c.timelineItems), partial: true);
        }
        return _header(
          context,
          count(files) + count(c.phoneView.files),
          complete: files,
        );
      },
    );
  }

  Widget _header(
    BuildContext context,
    int count, {
    bool partial = false,
    List<CloudFile>? complete,
  }) {
    final c = scope.controller;
    return AlbumContext(
      itemCount: count,
      partial: partial,
      includesSubfolders: c.albumIncludesSubfolders,
      subfolders: subfolderPaths(complete ?? c.items, c.directory),
      selected: scope.view.subfolder,
      canManageFolder: c.directory.isNotEmpty && c.target is! PhoneAlbumTarget,
      onSelect: scope.selectSubfolder,
      onOpenInDrive: () {
        scope.reset();
        c.openFolder(c.currentFolder);
      },
      onFolderActions: () => fileActions(context, c, c.currentFolder),
    );
  }
}
