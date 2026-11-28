import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/combined_library.dart';
import 'package:ncloud/features/account/account_controllers.dart';
import 'package:ncloud/features/account/account_registry.dart';
import 'package:ncloud/models.dart';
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

CloudFile _photo(String name, DateTime taken, {int size = 100}) => CloudFile(
  path: ['Photos', name],
  name: name,
  isDirectory: false,
  contentType: 'image/jpeg',
  size: size,
  taken: taken,
);

NextcloudClient _offline() => NextcloudClient(
  transport: MockClient((request) async => http.Response('', 500)),
);

void main() {
  late AccountRegistry registry;
  late AccountControllers controllers;
  late Map<AppController, List<CloudFile>> itemsByController;

  setUp(() async {
    registry = AccountRegistry(backend: _offline(), store: _MemorySession());
    await registry.load();
    itemsByController = {};
    controllers = AccountControllers(
      registry: registry,
      build: (account) {
        final controller = AppController(
          store: _MemorySession(),
          client: _offline(),
        );
        itemsByController[controller] = [];
        return controller;
      },
    );
  });

  tearDown(() => controllers.dispose());

  test('the combined timeline lists both accounts newest first', () async {
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'alice'));
    controllers.sync();
    final [home, work] = controllers.all.toList();
    itemsByController[home] = [_photo('home.jpg', DateTime.utc(2026, 5, 3))];
    itemsByController[work] = [_photo('work.jpg', DateTime.utc(2026, 5, 1))];

    final library = CombinedLibrary(
      controllers,
      itemsOf: (controller) => itemsByController[controller]!,
    );
    expect(
      [for (final item in library.items) item.file.name],
      ['home.jpg', 'work.jpg'],
    );
  });

  test('the same photo in two accounts is shown once', () async {
    await registry.add(_account('https://home.example', 'alice'));
    await registry.add(_account('https://work.example', 'alice'));
    controllers.sync();
    final [home, work] = controllers.all.toList();
    final taken = DateTime.utc(2026, 5, 2, 10);
    itemsByController[home] = [_photo('beach.jpg', taken, size: 42)];
    itemsByController[work] = [_photo('beach.jpg', taken, size: 42)];

    final library = CombinedLibrary(
      controllers,
      itemsOf: (controller) => itemsByController[controller]!,
    );
    final items = library.items;
    expect(items, hasLength(1));
    expect(items.single.sources, [
      _account('https://home.example', 'alice').storageKey,
      _account('https://work.example', 'alice').storageKey,
    ]);
  });

  test(
    'an item resolves to the controller of the account it came from',
    () async {
      await registry.add(_account('https://home.example', 'alice'));
      await registry.add(_account('https://work.example', 'alice'));
      controllers.sync();
      final [home, work] = controllers.all.toList();
      itemsByController[home] = [];
      itemsByController[work] = [_photo('work.jpg', DateTime.utc(2026, 5, 1))];

      final library = CombinedLibrary(
        controllers,
        itemsOf: (controller) => itemsByController[controller]!,
      );
      final item = library.items.single;
      expect(identical(library.controllerFor(item), work), isTrue);
    },
  );

  test(
    'a file resolves to the controller of the account that owns it',
    () async {
      await registry.add(_account('https://home.example', 'alice'));
      await registry.add(_account('https://work.example', 'alice'));
      controllers.sync();
      final [home, work] = controllers.all.toList();
      final homePhoto = _photo('home.jpg', DateTime.utc(2026, 5, 3));
      final workPhoto = _photo('work.jpg', DateTime.utc(2026, 5, 1));
      itemsByController[home] = [homePhoto];
      itemsByController[work] = [workPhoto];

      final library = CombinedLibrary(
        controllers,
        itemsOf: (controller) => itemsByController[controller]!,
      );
      expect(identical(library.controllerForFile(homePhoto), home), isTrue);
      expect(identical(library.controllerForFile(workPhoto), work), isTrue);
      expect(
        library.controllerForFile(_photo('stranger.jpg', DateTime.utc(2026))),
        isNull,
      );
    },
  );

  test(
    'a bulk selection is split by the account that owns each file',
    () async {
      await registry.add(_account('https://home.example', 'alice'));
      await registry.add(_account('https://work.example', 'alice'));
      controllers.sync();
      final [home, work] = controllers.all.toList();
      final homePhoto = _photo('home.jpg', DateTime.utc(2026, 5, 3));
      final workPhoto = _photo('work.jpg', DateTime.utc(2026, 5, 1));
      final morePhoto = _photo('more.jpg', DateTime.utc(2026, 5, 2));
      itemsByController[home] = [homePhoto, morePhoto];
      itemsByController[work] = [workPhoto];
      final library = CombinedLibrary(
        controllers,
        itemsOf: (controller) => itemsByController[controller]!,
      );

      final groups = CombinedLibrary.groupByOwner([
        homePhoto,
        workPhoto,
        morePhoto,
      ], (file) => library.controllerForFile(file) ?? home);
      expect([for (final f in groups[home]!) f.name], ['home.jpg', 'more.jpg']);
      expect([for (final f in groups[work]!) f.name], ['work.jpg']);
    },
  );
}
