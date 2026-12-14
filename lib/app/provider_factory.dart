import 'dart:convert';
import '../core/cloud/cloud_backend.dart';
import '../features/account/session_store.dart';
import '../providers/librephotos/librephotos_backend.dart';
import '../providers/nextcloud/nextcloud_client.dart';

/// Both the app and background workers use the same provider.
enum CloudService { nextcloud, librePhotos }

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
    if (raw != null && jsonDecode(raw)['provider'] == 'librephotos') {
      return CloudService.librePhotos;
    }
  } on Object {
    /* AccountSession reports the actual storage error. */
  }
  return CloudService.nextcloud;
}
