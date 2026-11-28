import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

void main() {
  test('a backend that does not describe itself supports everything', () {
    final backend = NextcloudClient(
      transport: MockClient((request) async => http.Response('', 500)),
    );
    addTearDown(backend.close);
    expect(capabilitiesOf(backend).files, isTrue);
    expect(capabilitiesOf(backend).deleteFiles, isTrue);
  });

  test('Nextcloud reports the full set of capabilities', () {
    final backend = NextcloudClient(
      transport: MockClient((request) async => http.Response('', 500)),
    );
    addTearDown(backend.close);
    final caps = (backend as CloudDescribed).capabilities;
    expect(caps.files, isTrue);
    expect(caps.photos, isTrue);
    expect(caps.sharing, isTrue);
    expect(caps.map, isTrue);
  });

  test('a described backend reports only what it declares', () {
    final backend = _PhotosOnly(
      transport: MockClient((request) async => http.Response('', 500)),
    );
    addTearDown(backend.close);
    final caps = capabilitiesOf(backend);
    expect(caps.photos, isTrue);
    expect(caps.files, isFalse);
    expect(caps.deleteFiles, isFalse);
  });
}

class _PhotosOnly extends NextcloudClient implements CloudDescribed {
  _PhotosOnly({required super.transport});

  @override
  CloudCapabilities get capabilities => const CloudCapabilities(photos: true);
}
