import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/features/account/account_registry.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_account.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

NextcloudAccount _account(String server, String user) => NextcloudAccount(
  server: Uri.parse(server),
  loginName: '$user@example.com',
  appPassword: 'app-password',
  userId: user,
  displayName: user,
);

void main() {
  late NextcloudClient backend;
  setUp(() {
    backend = NextcloudClient(
      transport: MockClient((request) async => http.Response('', 500)),
    );
  });
  tearDown(() => backend.close());

  test('two accounts on the same provider are both kept', () async {
    final store = MemoryAccountStore();
    final registry = AccountRegistry(backend: backend, store: store);
    await registry.load();
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'alice'));

    final reloaded = AccountRegistry(backend: backend, store: store);
    await reloaded.load();
    expect(reloaded.accounts.map((a) => a.storageKey), [
      _account('https://home.example', 'alice').storageKey,
      _account('https://work.example', 'alice').storageKey,
    ]);
    expect(
      reloaded.active?.storageKey,
      _account('https://home.example', 'alice').storageKey,
    );
  });

  test('the active account can be switched and survives a reload', () async {
    final store = MemoryAccountStore();
    final registry = AccountRegistry(backend: backend, store: store);
    await registry.load();
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'bob'));
    await registry.setActive(
      _account('https://work.example', 'bob').storageKey,
    );

    final reloaded = AccountRegistry(backend: backend, store: store);
    await reloaded.load();
    expect(reloaded.active?.displayName, 'bob');
  });

  test('removing the active account activates the next one', () async {
    final store = MemoryAccountStore();
    final registry = AccountRegistry(backend: backend, store: store);
    await registry.load();
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'bob'));
    await registry.remove(_account('https://home.example', 'alice').storageKey);
    expect(registry.active?.displayName, 'bob');
    await registry.remove(_account('https://work.example', 'bob').storageKey);
    expect(registry.active, isNull);
  });

  test(
    'a single account saved by the older app is read as one account',
    () async {
      final store = MemoryAccountStore()
        ..value = _account('https://home.example', 'alice').encode();
      final registry = AccountRegistry(backend: backend, store: store);
      await registry.load();
      expect(registry.accounts, hasLength(1));
      expect(
        registry.active?.storageKey,
        _account('https://home.example', 'alice').storageKey,
      );
    },
  );

  test('re-adding an account replaces it instead of duplicating it', () async {
    final store = MemoryAccountStore();
    final registry = AccountRegistry(backend: backend, store: store);
    await registry.load();
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://home.example', 'alice'));
    expect(registry.accounts, hasLength(1));
  });
}
