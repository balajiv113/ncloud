import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/models.dart';
import 'package:ncloud/features/backup/engine/existing_copy_scan.dart';

import '../../nextcloud_client_test.dart' as fixtures;

/// A cloud with stored checksums per folder, and a count of listings.
class _Cloud implements CloudChecksums {
  _Cloud(this.folders);

  final Map<String, ChecksumListing> folders;
  int listings = 0;

  @override
  Future<ChecksumListing> checksumListing(
    Account account,
    List<String> path,
  ) async {
    listings++;
    return folders[path.join('/')] ??
        const ChecksumListing(revision: '', files: [], folders: []);
  }
}

void main() {
  final cloud = _Cloud({
    'Photos': const ChecksumListing(
      revision: 'r1',
      files: [
        RemoteChecksum(['Photos', 'a.jpg'], 'abc'),
      ],
      folders: [
        ['Photos', 'Trips'],
      ],
    ),
    'Photos/Trips': const ChecksumListing(
      revision: 'r2',
      files: [
        RemoteChecksum(['Photos', 'Trips', 'b.jpg'], 'def'),
      ],
      folders: [],
    ),
  });
  final target = ScanTarget(
    session: fixtures.account,
    client: cloud,
    roots: const [
      ['Photos'],
    ],
  );

  test(
    'a phone photo is matched by its SHA-1, in any indexed folder',
    () async {
      final scan = ExistingCopyScan();
      final matches = await scan.run(
        targets: [target],
        photos: const [PhotoRef('p1', 'p1|1'), PhotoRef('p2', 'p2|1')],
        sha1Of: (photo) async => photo.id == 'p1' ? 'abc' : 'def',
      );

      expect(matches['p1']?.path, ['Photos', 'a.jpg']);
      expect(matches['p2']?.path, ['Photos', 'Trips', 'b.jpg']);
    },
  );

  test(
    'a photo with no matching SHA-1 is not matched, whatever its name',
    () async {
      final scan = ExistingCopyScan();
      final matches = await scan.run(
        targets: [target],
        photos: const [PhotoRef('p3', 'p3|1')],
        sha1Of: (photo) async => 'zzz',
      );

      expect(matches, isEmpty);
    },
  );

  test('a photo the phone cannot read is never matched', () async {
    final scan = ExistingCopyScan();
    final matches = await scan.run(
      targets: [target],
      photos: const [PhotoRef('p4', 'p4|1')],
      sha1Of: (photo) async => null,
    );

    expect(matches, isEmpty);
  });

  test('a kept hash is not computed again on the next scan', () async {
    final scan = ExistingCopyScan();
    var hashed = 0;
    Future<String?> sha1Of(PhotoRef photo) async {
      hashed++;
      return 'abc';
    }

    const photos = [PhotoRef('p1', 'p1|1')];
    await scan.run(targets: [target], photos: photos, sha1Of: sha1Of);
    await scan.run(targets: [target], photos: photos, sha1Of: sha1Of);

    expect(hashed, 1);
  });

  test('a changed photo version is hashed again', () async {
    final scan = ExistingCopyScan();
    var hashed = 0;
    Future<String?> sha1Of(PhotoRef photo) async {
      hashed++;
      return 'abc';
    }

    await scan.run(
      targets: [target],
      photos: const [PhotoRef('p1', 'p1|1')],
      sha1Of: sha1Of,
    );
    await scan.run(
      targets: [target],
      photos: const [PhotoRef('p1', 'p1|2')],
      sha1Of: sha1Of,
    );

    expect(hashed, 2);
  });

  test('each folder is listed once per scan, and the tree is walked', () async {
    final scan = ExistingCopyScan();
    cloud.listings = 0;
    await scan.run(
      targets: [target],
      photos: const [],
      sha1Of: (photo) async => null,
    );

    expect(cloud.listings, 2);
  });

  test('hashes saved by an earlier launch are not read again', () async {
    final scan = ExistingCopyScan()..seed({'p1|1': 'abc'});
    var hashed = 0;
    final matches = await scan.run(
      targets: [target],
      photos: const [PhotoRef('p1', 'p1|1'), PhotoRef('p2', 'p2|1')],
      sha1Of: (photo) async {
        hashed++;
        return 'def';
      },
    );

    expect(hashed, 1, reason: 'only the new photo is read');
    expect(matches['p1']?.path, ['Photos', 'a.jpg']);
    expect(matches['p2']?.path, ['Photos', 'Trips', 'b.jpg']);
  });

  test('hashes of photos no longer on the phone are dropped', () async {
    final scan = ExistingCopyScan()..seed({'gone|1': 'abc', 'kept|1': 'def'});
    scan.keepOnly({'kept|1'});

    expect(scan.hashes.keys, ['kept|1']);
  });
}
