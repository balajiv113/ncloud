import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/app/provider_factory.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';
import 'package:ncloud/providers/routing_backend.dart';

void main() {
  test('each entry point receives an independently owned provider', () {
    final foreground = createCloudBackend();
    final background = createCloudBackend();
    expect(foreground, isA<RoutingCloudBackend>());
    expect(background, isA<RoutingCloudBackend>());
    expect(identical(foreground, background), isFalse);
    foreground.close();
    background.close();
  });

  test('legacy sessions preserve account and storage identity', () {
    final legacy = jsonEncode({
      'server': 'https://cloud.example',
      'loginName': 'alice',
      'appPassword': 'test-password',
      'userId': 'uid',
      'displayName': 'Alice',
      'photoRoot': ['Photos'],
    });
    final client = NextcloudClient();
    addTearDown(client.close);
    final account = client.restoreAccount(legacy);
    expect(account.storageKey, 'https://cloud.example|uid');
    expect(account.photoRoot, ['Photos']);
    expect(account.loginName, 'alice');
    expect(
      client.restoreAccount(account.encode()).storageKey,
      account.storageKey,
    );
  });

  test('unknown providers are not treated as Nextcloud', () {
    final client = NextcloudClient();
    addTearDown(client.close);
    expect(
      () => client.restoreAccount(jsonEncode({'provider': 'unknown'})),
      throwsFormatException,
    );
  });
}
