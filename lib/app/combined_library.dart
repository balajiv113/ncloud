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

  /// A provisional match for the same photo across accounts: the same name,
  /// size, and capture time. Checksums will replace this once every provider
  /// reports them.
  static String? duplicateKeyOf(CloudFile file) {
    final taken = file.timelineDate?.toUtc().toIso8601String();
    if (taken == null) return null;
    return '${file.name}|${file.size}|$taken';
  }
}
