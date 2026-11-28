import 'dart:convert';

import '../../core/cloud/cloud_backend.dart';
import '../../models.dart';

/// Holds the storage for every signed-in account and which one is active.
abstract interface class AccountStore {
  Future<String?> read();
  Future<void> write(String value);
}

/// Keeps the accounts in memory, for tests.
class MemoryAccountStore implements AccountStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async => this.value = value;
}

/// Every account the user has signed in to, with the active one chosen. Several
/// accounts may use the same provider; each is identified by its
/// [Account.storageKey].
class AccountRegistry {
  AccountRegistry({required this.backend, required this.store});

  final CloudBackend backend;
  final AccountStore store;
  final List<Account> _accounts = [];
  String? _activeKey;

  List<Account> get accounts => List.unmodifiable(_accounts);
  Account? get active {
    for (final account in _accounts) {
      if (account.storageKey == _activeKey) return account;
    }
    return null;
  }

  /// Reads the saved accounts. Data saved by the single-account app (one
  /// encoded account, not a list) is read as one account.
  Future<void> load() async {
    final raw = await store.read();
    _accounts.clear();
    _activeKey = null;
    if (raw == null || raw.trim().isEmpty) return;
    final saved = jsonDecode(raw) as Map<String, dynamic>;
    if (!saved.containsKey('accounts')) {
      _accounts.add(backend.restoreAccount(raw));
      _activeKey = _accounts.single.storageKey;
      return;
    }
    for (final encoded in saved['accounts'] as List<dynamic>) {
      _accounts.add(backend.restoreAccount(encoded as String));
    }
    _activeKey = saved['active'] as String?;
    if (active == null && _accounts.isNotEmpty) {
      _activeKey = _accounts.first.storageKey;
    }
  }

  /// Adds [account], or replaces the saved one with the same key. The first
  /// account added becomes active.
  Future<void> add(Account account) async {
    final index = _accounts.indexWhere(
      (saved) => saved.storageKey == account.storageKey,
    );
    if (index >= 0) {
      _accounts[index] = account;
    } else {
      _accounts.add(account);
    }
    _activeKey ??= account.storageKey;
    await _save();
  }

  /// Makes the account with [storageKey] active. Does nothing if it is not
  /// signed in.
  Future<void> setActive(String storageKey) async {
    if (!_accounts.any((saved) => saved.storageKey == storageKey)) return;
    _activeKey = storageKey;
    await _save();
  }

  /// Signs out of the account with [storageKey]. If it was active, the first
  /// remaining account becomes active.
  Future<void> remove(String storageKey) async {
    _accounts.removeWhere((saved) => saved.storageKey == storageKey);
    if (_activeKey == storageKey) {
      _activeKey = _accounts.isEmpty ? null : _accounts.first.storageKey;
    }
    await _save();
  }

  Future<void> _save() => store.write(
    jsonEncode({
      'active': _activeKey,
      'accounts': [for (final account in _accounts) account.encode()],
    }),
  );
}
