import '../core/cloud/cloud_backend.dart';
import '../providers/nextcloud/nextcloud_client.dart';

/// Both the app and background workers use the same provider.
CloudBackend createCloudBackend() => NextcloudClient();
