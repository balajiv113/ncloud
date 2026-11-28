import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'account_registry.dart';

/// The saved accounts. The value holds the account registry, and data saved by
/// the single-account app is read as one account.
abstract interface class SessionStore implements AccountStore {
  @override
  Future<String?> read();
  @override
  Future<void> write(String value);
  Future<void> clear();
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
