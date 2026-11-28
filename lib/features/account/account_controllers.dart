import '../../app/app_controller.dart';
import '../../models.dart';
import 'account_registry.dart';

/// Builds the controller for one account. The caller supplies the provider
/// client and the store, so each account can use its own provider.
typedef AccountControllerBuilder = AppController Function(Account account);

/// One [AppController] per signed-in account, kept in step with the registry:
/// accounts added to the registry get a controller, and removed accounts have
/// theirs disposed.
class AccountControllers {
  AccountControllers({required this.registry, required this.build});

  final AccountRegistry registry;
  final AccountControllerBuilder build;
  final Map<String, AppController> _byKey = {};

  /// The keys whose controllers this set built, and so disposes. Adopted
  /// controllers belong to whoever created them.
  final Set<String> _built = {};

  /// Registers [controller] as the one for the account with [storageKey], for a
  /// controller the app already created. [sync] will not build another for it.
  void adopt(String storageKey, AppController controller) {
    _byKey[storageKey] = controller;
  }

  /// Every controller, in the order the accounts were added.
  Iterable<AppController> get all => [
    for (final account in registry.accounts) ?_byKey[account.storageKey],
  ];

  /// Each signed-in account's key and controller, in registry order.
  List<(String, AppController)> get entries => [
    for (final account in registry.accounts)
      if (_byKey[account.storageKey] case final controller?)
        (account.storageKey, controller),
  ];

  /// The controller for the account with [storageKey], if signed in.
  AppController? of(String storageKey) => _byKey[storageKey];

  /// Creates controllers for new accounts and disposes those of removed ones.
  void sync() {
    final keys = {for (final account in registry.accounts) account.storageKey};
    for (final key in _byKey.keys.toList()) {
      if (keys.contains(key)) continue;
      final removed = _byKey.remove(key)!;
      if (_built.remove(key)) removed.dispose();
    }
    for (final account in registry.accounts) {
      if (_byKey.containsKey(account.storageKey)) continue;
      final controller = build(account);
      controller.account = account;
      _byKey[account.storageKey] = controller;
      _built.add(account.storageKey);
    }
  }

  void dispose() {
    for (final key in _built) {
      _byKey[key]?.dispose();
    }
    _built.clear();
    _byKey.clear();
  }
}
