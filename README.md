# ncloud

A Flutter app for Android and iOS that brings your Nextcloud photos, videos
and files into a modern, private interface.

ncloud talks directly to your own Nextcloud server. There is no ncloud backend,
no account to create with us, and no telemetry.

> **Status: early preview.** Core browsing, albums, sharing, and phone backup
> work, but the app is not yet at feature parity with Immich. See
> [docs/IMMICH_PARITY.md](docs/IMMICH_PARITY.md) for what is done and what is
> planned. Development notes and release history are in
> [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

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
- **Phone backup:** automatic backup of chosen phone albums on Android and iOS.
- **Offline:** save originals for offline viewing.

## Requirements

- A Nextcloud server reachable over **HTTPS** with a valid certificate.
  Self-signed certificates and plain HTTP are not supported.
- Optional: the Memories app (timeline index, memories, and people).

## Sign in

ncloud uses one Nextcloud account for browsing and backups. On upgrade, it
restores the previously active Nextcloud login. If another provider was active,
sign in to Nextcloud to continue. The app never picks a different saved account.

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
