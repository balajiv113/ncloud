# ncloud

A Flutter app for Android and iOS for your Nextcloud files and photos or a
self-hosted LibrePhotos library. One login is active at a time.

![Nextcloud login, LibrePhotos login and the signed-in account card with sample data](docs/provider-login.png)

Pick a service before entering credentials. On compact screens or with more
than two providers, **Change provider** opens a scrollable list. Reconnect
keeps the current server and requires the same owner. Sign out to switch.

ncloud talks directly to your chosen server. There is no ncloud backend,
no account to create with us, and no telemetry.

> **Status: preview.** Android previews use a development signer. See the
> [privacy policy](https://balajiv113.github.io/ncloud/privacy-policy/), [support guide](https://balajiv113.github.io/ncloud/) and
> [store release instructions](docs/RELEASE.md).

## Features

- **Photos:** photos and videos by date, with fast scrubbing and memory cards
  for past years (via the Memories app, when installed).
- **Albums:** create Nextcloud albums, add existing originals without uploading
  them again, choose local covers and see phone albums awaiting backup.
- **Drive:** choose list or grid, navigate folders and manage a multi-file
  upload queue. Stop after the current file without losing finished uploads.
- **Map:** photos with location data, using OpenStreetMap tiles on request.
- **People:** face groups from Memories' Recognize app.
- **Sharing:** public links and user shares.
- **Phone backup:** device folders and gallery backups on Android, Photos albums on iOS.
- **Photo exports:** one-time Google Photos and Snapchat Memories imports with local date and location restoration.
- **Offline:** save originals for offline viewing.

## Requirements

- A Nextcloud or LibrePhotos server reachable over **HTTPS** with a valid certificate.
  Self-signed certificates and plain HTTP are not supported.
- Optional: the Memories app (timeline index, memories, and people).

## LibrePhotos (feature branch)

Select **LibrePhotos** at the top of the sign-in screen, enter your server's HTTPS
base address (without `/api`) and tap **Continue**. nCloud checks the server's
sign-in options before asking for credentials. Use a local LibrePhotos username
and password, or choose a supported single sign-on provider. Enter identity
provider credentials only in the browser. The app stores the returned session
in platform secure storage, not your password.
Use **Settings → Reconnect** for the same account. To change services or users,
sign out first. This clears local account data including offline downloads and
backup rules. Both providers use the same app ID; this branch is not a second
side-by-side installation.

Tested against LibrePhotos 1.8.0. The service supplies a dated timeline, photo
and video originals, albums, search, favorites, people, map, trash and public
photo links. Configure a writable library and enable uploads on the server for
device backups and ZIP imports. Uploads are matched by content and sent in
chunks; the server decides the destination and indexes them asynchronously.
Refresh after processing. Imported dates and locations must be embedded in
the media; standalone XMP companions are not uploaded.

General file management, server folder destinations, Nextcloud user/group
shares and automatic removal of phone originals are not available for
LibrePhotos. A server import acknowledgement is not an independent verification
of a recoverable original.

### LibrePhotos single sign-on (OIDC)

LibrePhotos 1.8.0 supports browser SSO for its website but does not include
the mobile exchange endpoints. Use a server build with [mobile SSO support](https://github.com/LibrePhotos/librephotos/blob/dev/apps/docs/docs/user-guide/settings/single-sign-on.md#mobile-app)
(documented for 1.9.0). Configure OIDC and the public URL on LibrePhotos.
Add the nCloud callback to the server's allowed mobile redirects and restart
the backend, retaining the entries you already use. For example:

```
MOBILE_SSO_REDIRECTS=librephotos://,app.ncloud.ncloud://login
```

This is the return from **LibrePhotos to the mobile app**, not the redirect
registered with the identity provider. The browser handles SSO and MFA.
On Android an Auth Tab capable browser is required. On iOS the app uses
the system web authentication session.
nCloud checks the return against the current sign-in attempt and exchanges a
one-time code with LibrePhotos using PKCE. The standard reconnect and
single-account checks apply. Signing out of nCloud does not sign you out of
your browser's identity provider.

The optional `test/providers/librephotos/librephotos_live_test.dart` fixture
expects a **disposable** loopback instance at `http://localhost:18092`, with a
`journey` test account, uploads enabled and a writable scan directory. Set
`NCLOUD_LP_TEST` to the test password in the test environment. The test creates
sample media and an album, shares and revokes a fixture link, and trashes then
restores the uploaded fixture. `--dart-define=VERIFY_MEDIA=true` also checks
video range reads with an FFmpeg-generated clip.

## Nextcloud sign-in

ncloud uses one Nextcloud account for browsing and backups. On upgrade, it
restores the previously active Nextcloud login. The app never picks a different saved account.

1. Enter your server address, such as `https://cloud.example.com`.
2. Approve access in your browser, or use **Use an app password instead** and
   create an app password in Nextcloud under Personal settings → Security.
   Do not enter your main password.

To renew an expired login, use **Settings → Reconnect** with the same server
and user. This keeps backup rules, history, your photo source and offline files.
To change servers, use **Settings → Sign out**. This clears local credentials,
backup rules for the signed-in account and cached files. Server files and
original phone photos are unaffected.

## Smart albums

Albums appear as ncloud discovers them. You can browse Photos while discovery
continues. To narrow a large folder tree, open **Albums → View options →
Choose photo source** and select the folder containing your photo library.
The first folder with its own photos or videos on each branch becomes an album.
An album includes its subfolders. Loose photos at the source root do not hide
the albums below it. A completed catalogue stays visible during refresh.

## Back up your phone

1. Open **Set up backup** on Photos or **Settings → Backup**, then tap **Add backup**.
2. Choose the source and a destination folder on Nextcloud.
3. Keep **Manual** or choose **Daily** where supported. Wi-Fi only is on by default.
4. Tap **Save** to preview the first backup. Choose **Start backup** to start now
   or **Not now** to leave the saved rule and its schedule in place.

Tap the cloud icon on Photos for progress, pause and retry controls. Open
**View activity** on a backup to inspect the current files and recent runs. After
sign-in, allow photo access to see local photos alongside your library by
default. You can turn this off in **Settings → Photos on this phone**.

**Remove from device after upload** is off by default. For Android gallery
and iOS Photos rules, enabling it sends newly uploaded originals (including
favorites) to device trash after a successful run and verification. The phone
may require confirmation. This can affect other devices using iCloud Photos.
Existing cloud matches are skipped. Changes to backed-up originals can update
the corresponding server copy when its revision still matches the receipt.

## Import Google Photos or Snapchat Memories

1. Open **Backup → Add backup → What to back up → Photo export**.
2. Select all original ZIP parts from one export together. Include Google's
   supplemental metadata or Snapchat's `json/memories_history.json`. The
   Snapchat history can also be selected alongside the ZIPs. Links alone do
   not contain the media. Choose the service if automatic detection is unsure.
3. Check the estimated storage requirement, choose the exact Nextcloud folder
   and tap **Prepare**. Preparation takes place locally and can be cancelled.
4. Review dates and file counts before starting the upload. Media goes into
   the chosen folder without album or year subfolders. Different files that
   share a name receive a number. Unsupported metadata formats may get XMP
   companions.

Imports are one-time transfers. They have no schedule and are excluded from
**Back up all**. Pause or retry unfinished uploads from the import card.
On completion, the working media is released. Keep your original ZIPs.
The date report is available under **More → Check uploaded dates** until
you remove the import.

## Browsing and cleanup

- Swipe between phone and server items in date order. Swipe up for details or
  down to close the viewer when the photo is not zoomed in.
- Use **Settings → Offline files** to access downloaded originals. Clearing
  previews keeps these files and your view preferences.
- **Free up space** checks the selected album against Nextcloud before showing
  candidates and again before each system confirmation. Review the files first.
  The displayed size is an estimate, not a guarantee of immediately freed space.
  Removing an item from iOS Photos also affects devices using iCloud Photos.

See the [revamp walkthrough and validation matrix](docs/REVAMP_VALIDATION.md).

## Build from source

Requirements: Flutter 3.50.1 (stable), Java 17, Android SDK (for Android) and
Xcode (for iOS).

```sh
flutter pub get
flutter run            # on a connected device or emulator
flutter test           # unit tests
flutter analyze        # static analysis
```

For Android, `flutter build apk --debug` builds an installable APK. For iOS,
open `ios/Runner.xcworkspace` in Xcode after `flutter pub get`.

## Contributing

Issues and pull requests are welcome. Please run `flutter analyze` and
`flutter test` before opening a pull request. The CI workflow in
`.github/workflows/build.yml` runs these checks along with device tests.

## License

MIT. See [LICENSE](LICENSE).
