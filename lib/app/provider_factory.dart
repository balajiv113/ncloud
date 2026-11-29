import '../core/cloud/cloud_backend.dart';
import '../providers/immich/immich_backend.dart';
import '../providers/nextcloud/nextcloud_client.dart';
import '../providers/routing_backend.dart';

/// The app's provider: routes each account to the provider that owns it, so
/// Nextcloud and Immich accounts can be held together.
CloudBackend createCloudBackend() =>
    RoutingCloudBackend(nextcloud: NextcloudClient(), immich: ImmichBackend());
