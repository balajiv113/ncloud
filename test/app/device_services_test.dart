import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/app/app_controller.dart';
import 'package:ncloud/app/device_services.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

import '../app_test.dart' show MemoryStore;
import '../nextcloud_client_test.dart' as fixtures;

NextcloudClient _offline() => NextcloudClient(
  transport: MockClient((request) async => http.Response('', 500)),
);

void main() {
  test('two controllers share one backup engine and one set of services', () {
    final services = DeviceServices(
      client: _offline(),
      activeAccount: () => fixtures.account,
    );
    addTearDown(services.dispose);
    final first = AppController(
      store: MemoryStore(),
      client: _offline(),
      services: services,
    );
    final second = AppController(
      store: MemoryStore(),
      client: _offline(),
      services: services,
    );
    addTearDown(first.dispose);
    addTearDown(second.dispose);

    expect(identical(first.backup, second.backup), isTrue);
    expect(identical(first.backup, services.backup), isTrue);
  });

  test('a backup change reaches every listener on the shared services', () {
    final services = DeviceServices(
      client: _offline(),
      activeAccount: () => fixtures.account,
    );
    addTearDown(services.dispose);
    var changes = 0;
    services.onServerChanged(() => changes++);
    services.backup.notifyServerChanged();
    expect(changes, 1);
  });

  test('disposing one controller leaves the shared services running', () {
    final services = DeviceServices(
      client: _offline(),
      activeAccount: () => fixtures.account,
    );
    addTearDown(services.dispose);
    final first = AppController(
      store: MemoryStore(),
      client: _offline(),
      services: services,
    );
    final backup = services.backup;
    first.dispose();
    expect(() => backup.notifyServerChanged(), returnsNormally);
    expect(services.backup, same(backup));
  });

  test('a controller without services owns its own', () {
    final controller = AppController(store: MemoryStore(), client: _offline());
    addTearDown(controller.dispose);
    expect(controller.backup, isNotNull);
    expect(identical(controller.backup, controller.backup), isTrue);
  });
}
