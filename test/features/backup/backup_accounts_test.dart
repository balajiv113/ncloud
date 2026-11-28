import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/state/backup_controller.dart';

import '../../nextcloud_client_test.dart' as fixtures;
import 'backup_controller_test.dart' show CloudFolders;

void main() {
  test('a rule can run for an account other than the active one', () {
    final active = fixtures.account;
    final other = fixtures.account.withPhotoRoot(const ['Other']);
    final otherKey = syncAccount(other);
    final controller = BackupController(
      client: CloudFolders(),
      account: () => active,
      signedInAccount: (key) => key == otherKey ? other : null,
    );
    addTearDown(controller.dispose);

    expect(
      controller.canRunFor(_pair(syncAccount(active))),
      isTrue,
      reason: 'the active account',
    );
    expect(controller.canRunFor(_pair(otherKey)), isTrue);
    expect(controller.canRunFor(_pair('someone-else|nobody')), isFalse);
  });

  test('without a lookup only the active account can run', () {
    final active = fixtures.account;
    final controller = BackupController(
      client: CloudFolders(),
      account: () => active,
    );
    addTearDown(controller.dispose);
    expect(controller.canRunFor(_pair('someone-else|nobody')), isFalse);
  });
}

FolderPair _pair(String account) => FolderPair(
  id: 'rule',
  account: account,
  name: 'Camera Roll',
  folder: const DeviceFolder('camera', 'Camera', 'camera'),
  remote: const ['Backup'],
);
