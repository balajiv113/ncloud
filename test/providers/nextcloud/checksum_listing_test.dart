import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/providers/nextcloud/nextcloud_client.dart';

import '../../nextcloud_client_test.dart' as fixtures;

const _listing = '''
<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
  <d:response>
    <d:href>/nextcloud/remote.php/dav/files/alice/Photos/</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype><d:collection/></d:resourcetype>
        <d:getetag>"folder-rev-1"</d:getetag>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/files/alice/Photos/Trips/</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype><d:collection/></d:resourcetype>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/files/alice/Photos/a.jpg</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype/>
        <d:getetag>"file-etag"</d:getetag>
        <d:getcontentlength>512</d:getcontentlength>
        <d:getlastmodified>Tue, 14 Nov 2023 22:13:20 GMT</d:getlastmodified>
        <oc:checksums><oc:checksum>SHA1:ABCDEF0123 MD5:9f</oc:checksum></oc:checksums>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/files/alice/Photos/b.jpg</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype/>
        <d:getetag>"file-etag-2"</d:getetag>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
</d:multistatus>
''';

void main() {
  test(
    'a folder listing gives its revision, files with stored SHA-1s, and subfolders',
    () {
      final listing = NextcloudClient.parseChecksumListing(
        _listing,
        fixtures.account,
        ['Photos'],
      );

      expect(listing.revision, '"folder-rev-1"');
      expect(listing.folders.map((f) => f.join('/')), ['Photos/Trips']);
      expect(listing.files.map((f) => f.path.join('/')), [
        'Photos/a.jpg',
        'Photos/b.jpg',
      ]);
      expect(listing.files.first.sha1, 'abcdef0123');
      expect(listing.files.first.etag, '"file-etag"');
      expect(listing.files.first.size, 512);
      expect(
        listing.files.first.modified,
        DateTime.utc(2023, 11, 14, 22, 13, 20),
      );
    },
  );

  test('a file without a stored SHA-1 is listed with none, never guessed', () {
    final listing = NextcloudClient.parseChecksumListing(
      _listing,
      fixtures.account,
      ['Photos'],
    );

    expect(listing.files.last.sha1, isNull);
  });
}
