import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/core/cloud/cloud_backend.dart';
import 'package:ncloud/features/backup/engine/checksum_index.dart';

List<String> hits(ChecksumIndex index, String sha1) => [
  for (final (account, path) in index.lookup(sha1))
    '$account:${path.join('/')}',
];

void main() {
  test(
    'a phone photo is found by its SHA-1, in whichever account holds it',
    () {
      final index = ChecksumIndex()
        ..store(
          account: 'alice',
          folder: ['Photos', 'Trips'],
          revision: 'r1',
          files: const [
            RemoteChecksum(['Photos', 'Trips', 'a.jpg'], 'abc'),
          ],
        )
        ..store(
          account: 'bob',
          folder: ['Photos'],
          revision: 'r1',
          files: const [
            RemoteChecksum(['Photos', 'b.jpg'], 'def'),
          ],
        );

      expect(hits(index, 'abc'), ['alice:Photos/Trips/a.jpg']);
      expect(hits(index, 'def'), ['bob:Photos/b.jpg']);
      expect(hits(index, 'missing'), isEmpty);
    },
  );

  test('the same photo in two accounts is reported for both', () {
    final index = ChecksumIndex()
      ..store(
        account: 'alice',
        folder: ['Photos'],
        revision: 'r1',
        files: const [
          RemoteChecksum(['Photos', 'a.jpg'], 'abc'),
        ],
      )
      ..store(
        account: 'bob',
        folder: ['Photos', 'Copy'],
        revision: 'r7',
        files: const [
          RemoteChecksum(['Photos', 'Copy', 'a.jpg'], 'abc'),
        ],
      );

    expect(hits(index, 'abc'), ['alice:Photos/a.jpg', 'bob:Photos/Copy/a.jpg']);
  });

  test('a file with no stored SHA-1 is never matched', () {
    final index = ChecksumIndex()
      ..store(
        account: 'alice',
        folder: ['Photos'],
        revision: 'r1',
        files: const [
          RemoteChecksum(['Photos', 'a.jpg'], null),
        ],
      );

    expect(hits(index, 'abc'), isEmpty);
  });

  test('a folder is current only at the revision it was read at', () {
    final index = ChecksumIndex()
      ..store(
        account: 'alice',
        folder: ['Photos'],
        revision: 'r1',
        files: const [],
      );

    expect(
      index.isCurrent(account: 'alice', folder: ['Photos'], revision: 'r1'),
      isTrue,
    );
    expect(
      index.isCurrent(account: 'alice', folder: ['Photos'], revision: 'r2'),
      isFalse,
    );
    expect(
      index.isCurrent(account: 'bob', folder: ['Photos'], revision: 'r1'),
      isFalse,
    );
  });

  test('removing an account drops only its copies', () {
    final index = ChecksumIndex()
      ..store(
        account: 'alice',
        folder: ['Photos'],
        revision: 'r1',
        files: const [
          RemoteChecksum(['Photos', 'a.jpg'], 'abc'),
        ],
      )
      ..store(
        account: 'bob',
        folder: ['Photos'],
        revision: 'r1',
        files: const [
          RemoteChecksum(['Photos', 'a.jpg'], 'abc'),
        ],
      );

    index.drop('alice');

    expect(hits(index, 'abc'), ['bob:Photos/a.jpg']);
  });
}
