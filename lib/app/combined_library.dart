import '../core/sources/merged_timeline.dart';
import '../features/account/account_controllers.dart';
import '../models.dart';
import 'app_controller.dart';

/// The Timeline across every signed-in account, with each item's sources. The
/// controller that owns an item is found from its source key, so actions go to
/// the account the file belongs to.
class CombinedLibrary {
  CombinedLibrary(
    this.controllers, {
    List<CloudFile> Function(AppController controller)? itemsOf,
  }) : _itemsOf = itemsOf ?? ((controller) => controller.timelineItems);

  final AccountControllers controllers;
  final List<CloudFile> Function(AppController controller) _itemsOf;

  /// The newest-first items from every account, merged. Items that look like the
  /// same photo in two accounts are shown once.
  List<MergedItem> get items => mergeSources({
    for (final (key, controller) in controllers.entries)
      key: _itemsOf(controller),
  }, duplicateKey: duplicateKeyOf);

  /// The controller for the account that [item] was shown from first.
  AppController? controllerFor(MergedItem item) =>
      controllers.of(item.sources.first);

  /// The controller of the account that owns [file], found from the combined
  /// items, or null when no signed-in account has it in its timeline.
  AppController? controllerForFile(CloudFile file) {
    for (final item in items) {
      if (item.file.key == file.key) return controllerFor(item);
    }
    return null;
  }

  /// A provisional match for the same photo across accounts: the same name,
  /// size, and capture time. Checksums will replace this once every provider
  /// reports them.
  static String? duplicateKeyOf(CloudFile file) {
    final taken = file.timelineDate?.toUtc().toIso8601String();
    if (taken == null) return null;
    return '${file.name}|${file.size}|$taken';
  }

  /// Splits [files] into the groups of the controllers that own them, keeping
  /// the order of each group. [ownerOf] decides the owner of each file.
  static Map<AppController, List<CloudFile>> groupByOwner(
    Iterable<CloudFile> files,
    AppController Function(CloudFile file) ownerOf,
  ) {
    final groups = <AppController, List<CloudFile>>{};
    for (final file in files) {
      (groups[ownerOf(file)] ??= []).add(file);
    }
    return groups;
  }
}
