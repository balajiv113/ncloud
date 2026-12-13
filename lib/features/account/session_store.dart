import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/cloud/cloud_backend.dart';
import '../../models.dart';

/// One provider-encoded login, shared with background workers.
abstract interface class SessionStore {
  Future<String?> read();
  Future<void> write(String value);
  Future<void> clear();
}

extension SavedSession on SessionStore {
  Future<Account?> readSession(CloudBackend client) async {
    final raw = await read();
    if (raw == null || raw.trim().isEmpty) return null;
    final saved = jsonDecode(raw);
    if (saved is! Map) throw const FormatException('Invalid saved session.');
    Account decode(String value) {
      try {
        return client.restoreAccount(value);
      } on TypeError {
        // Missing or wrongly typed fields in an older saved record.
        throw const FormatException('Invalid saved account.');
      }
    }

    if (!saved.containsKey('accounts')) return decode(raw);

    // Older builds stored a registry. Never switch to a different account
    // when the selected provider is unavailable, even in a background job.
    final active = saved['active'];
    final entries = saved['accounts'];
    if (entries is! List || active is! String) return null;
    for (final value in entries.whereType<String>()) {
      try {
        final account = decode(value);
        if (account.storageKey == active) return account;
      } on FormatException {
        // Other providers have their own account formats.
        continue;
      }
    }
    return null;
  }
}

class SecureSessionStore implements SessionStore {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );
  static const _key = 'ncloud.account.v1';

  @override
  Future<String?> read() => _storage.read(key: _key);
  @override
  Future<void> write(String value) => _storage.write(key: _key, value: value);
  @override
  Future<void> clear() => _storage.delete(key: _key);
}
