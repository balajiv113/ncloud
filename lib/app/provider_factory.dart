import 'dart:convert';
import '../core/cloud/cloud_backend.dart';
import '../features/account/session_store.dart';
import '../providers/librephotos/librephotos_backend.dart';
import '../providers/nextcloud/nextcloud_client.dart';

enum LoginMethod { browserWithAppPassword, password }

/// Stable storage keys, labels and sign-in methods for both the foreground
/// selector and background workers. Labels never identify saved accounts.
enum CloudService {
  nextcloud('nextcloud', 'Nextcloud', LoginMethod.browserWithAppPassword),
  librePhotos('librephotos', 'LibrePhotos', LoginMethod.password);

  const CloudService(this.id, this.label, this.login);
  final String id;
  final String label;
  final LoginMethod login;
}

CloudService serviceFor(CloudBackend backend) => switch (backend) {
  LibrePhotosBackend() => CloudService.librePhotos,
  _ => CloudService.nextcloud,
};

CloudBackend createCloudBackend({
  CloudService service = CloudService.nextcloud,
  SessionStore? store,
}) => switch (service) {
  CloudService.nextcloud => NextcloudClient(),
  CloudService.librePhotos => LibrePhotosBackend(store: store),
};

/// Read the discriminator only. Each provider still validates its own session;
/// a failed restore never silently signs in to a second account.
Future<CloudService> savedProvider(SessionStore store) async {
  try {
    final raw = await store.read();
    if (raw != null) {
      final id = jsonDecode(raw)['provider'];
      for (final service in CloudService.values) {
        if (service.id == id) return service;
      }
    }
  } on Object {
    /* AccountSession reports the actual storage error. */
  }
  return CloudService.nextcloud;
}
