import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/providers/immich/immich_backend.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';
import 'package:ncloud/providers/routing_backend.dart';

import '../nextcloud_client_test.dart' as fixtures;

/// Records which provider each call reached, and answers the calls the test
/// makes with nothing.
class _Recorder implements CloudBackend {
  _Recorder(this.name);

  final String name;
  final List<String> calls = [];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(
      RegExp(r'"(.*)"').firstMatch(invocation.memberName.toString())!.group(1)!,
    );
    return Future<void>.value();
  }
}

void main() {
  final immichAccount = ImmichAccount(
    server: Uri.parse('https://photos.example.net'),
    apiKey: 'key',
    userId: 'u1',
    displayName: 'Alice',
  );
  final file = CloudFile(
    path: const ['Immich', 'a'],
    name: 'a',
    isDirectory: false,
    id: 'a',
  );

  test('a call on an Immich account reaches only the Immich backend', () async {
    final nextcloud = _Recorder('nextcloud');
    final immich = _Recorder('immich');
    final routing = RoutingCloudBackend(nextcloud: nextcloud, immich: immich);
    await routing.delete(immichAccount, file);
    expect(immich.calls, ['delete']);
    expect(nextcloud.calls, isEmpty);
  });

  test(
    'a call on a Nextcloud account reaches only the Nextcloud backend',
    () async {
      final nextcloud = _Recorder('nextcloud');
      final immich = _Recorder('immich');
      final routing = RoutingCloudBackend(nextcloud: nextcloud, immich: immich);
      await routing.setFavorite(fixtures.account, file, true);
      expect(nextcloud.calls, ['setFavorite']);
      expect(immich.calls, isEmpty);
    },
  );

  test('saved accounts come back from the provider that wrote them', () {
    final routing = RoutingCloudBackend(
      nextcloud: NextcloudClient(
        transport: MockClient((request) async => http.Response('', 500)),
      ),
      immich: ImmichBackend(),
    );
    addTearDown(routing.close);
    final immich = routing.restoreAccount(immichAccount.encode());
    expect(immich, isA<ImmichAccount>());
    final nextcloud = routing.restoreAccount(fixtures.account.encode());
    expect(nextcloud, isNot(isA<ImmichAccount>()));
    expect(nextcloud.storageKey, fixtures.account.storageKey);
    expect(jsonDecode(immichAccount.encode())['provider'], 'immich');
  });

  test('the routing backend describes the full set and can search', () {
    final routing = RoutingCloudBackend(
      nextcloud: _Recorder('n'),
      immich: _Recorder('i'),
    );
    expect((routing as CloudDescribed).capabilities.files, isTrue);
    expect(routing, isA<CloudSearch>());
  });
}
