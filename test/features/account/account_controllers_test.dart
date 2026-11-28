import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/features/account/account_controllers.dart';
import 'package:ncloud/features/account/account_registry.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_account.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

class _MemorySession extends MemoryAccountStore implements SessionStore {
  @override
  Future<void> clear() async => value = null;
}

NextcloudAccount _account(String server, String user) => NextcloudAccount(
  server: Uri.parse(server),
  loginName: '$user@example.com',
  appPassword: 'app-password',
  userId: user,
  displayName: user,
);

void main() {
  test(
    'an adopted controller is used and not built or disposed by the set',
    () async {
      final store = _MemorySession();
      final registry = AccountRegistry(
        backend: NextcloudClient(
          transport: MockClient((request) async => http.Response('', 500)),
        ),
        store: store,
      );
      await registry.load();
      await registry.add(_account('https://home.example', 'alice'));
      final adopted = AppController(
        store: store,
        client: NextcloudClient(
          transport: MockClient((request) async => http.Response('', 500)),
        ),
      );
      var built = 0;
      final set = AccountControllers(
        registry: registry,
        build: (account) {
          built++;
          return AppController(
            store: store,
            client: NextcloudClient(
              transport: MockClient((request) async => http.Response('', 500)),
            ),
          );
        },
      );
      addTearDown(set.dispose);
      set.adopt(_account('https://home.example', 'alice').storageKey, adopted);
      set.sync();
      expect(built, 0);
      expect(identical(set.all.single, adopted), isTrue);

      await registry.remove(
        _account('https://home.example', 'alice').storageKey,
      );
      set.sync();
      expect(set.all, isEmpty);
      expect(() => adopted.addListener(() {}), returnsNormally);
      adopted.dispose();
    },
  );

  late _MemorySession store;
  late AccountRegistry registry;
  late List<AppController> built;
  late AccountControllers controllers;

  setUp(() async {
    store = _MemorySession();
    registry = AccountRegistry(
      backend: NextcloudClient(
        transport: MockClient((request) async => http.Response('', 500)),
      ),
      store: store,
    );
    await registry.load();
    built = [];
    controllers = AccountControllers(
      registry: registry,
      build: (account) {
        final controller = AppController(
          store: store,
          client: NextcloudClient(
            transport: MockClient((request) async => http.Response('', 500)),
          ),
        );
        built.add(controller);
        return controller;
      },
    );
  });

  tearDown(() => controllers.dispose());

  test('each signed-in account gets its own controller', () async {
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'alice'));
    controllers.sync();

    expect(built, hasLength(2));
    final home = controllers.of(
      _account('https://home.example', 'alice').storageKey,
    );
    final work = controllers.of(
      _account('https://work.example', 'alice').storageKey,
    );
    expect(identical(home, work), isFalse);
    expect(home?.account?.serverLabel, 'https://home.example');
    expect(work?.account?.serverLabel, 'https://work.example');
  });

  test('syncing again does not build controllers twice', () async {
    await registry.add(_account('https://home.example', 'alice'));
    controllers.sync();
    controllers.sync();
    expect(built, hasLength(1));
    expect(controllers.all, hasLength(1));
  });

  test('removing an account disposes its controller', () async {
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'alice'));
    controllers.sync();
    final removed = controllers.of(
      _account('https://home.example', 'alice').storageKey,
    )!;

    await registry.remove(_account('https://home.example', 'alice').storageKey);
    controllers.sync();

    expect(controllers.all, hasLength(1));
    expect(
      controllers.of(_account('https://home.example', 'alice').storageKey),
      isNull,
    );
    expect(() => removed.addListener(() {}), throwsStateError);
  });
}
