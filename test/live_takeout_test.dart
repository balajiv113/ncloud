import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/backup/archive/archive_upload.dart';
import 'package:ncloud/features/backup/archive/takeout_archive.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

/// Imports a Takeout export into a real Nextcloud server. Set
/// LIVE_TAKEOUT=true, TAKEOUT_ZIP to the export, and NEXTCLOUD_TEST_PASSWORD.
void main() {
  final live = Platform.environment['LIVE_TAKEOUT'] == 'true';
  final zip = Platform.environment['TAKEOUT_ZIP'] ?? '';
  final password = Platform.environment['NEXTCLOUD_TEST_PASSWORD'] ?? '';

  test(
    'a Takeout export imports its same-named photos into the account',
    () async {
      final client = NextcloudClient();
      addTearDown(client.close);
      final account = await client.authenticate(
        Uri.parse('http://127.0.0.1:8080'),
        'ncloud-ci',
        password,
      );
      final folder = ['Imports', 'takeout-live'];
      final upload = ArchiveUpload(
        client: client,
        archive: TakeoutArchive.open(File(zip)),
      );

      final first = await upload.run(target: account, targetPath: folder);
      expect(first.failed, 0);
      expect(first.copied, 2);

      final again = await upload.run(target: account, targetPath: folder);
      expect(again.copied, 0);
      expect(again.skipped, 2);

      final listing = await client.listFolder(account, folder);
      final names = listing.children.map((c) => c.name).toSet();
      expect(names, containsAll(['IMG.png', 'IMG (2).png']));
      expect(names, isNot(contains('metadata.json')));
    },
    skip: live ? false : 'set LIVE_TAKEOUT=true to run against the server',
  );
}
