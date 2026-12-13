# nCloud revamp: walkthrough and validation

The primary navigation is the floating **Photos · Albums · Drive** dock.
All three panes use one Nextcloud session. The screens below use sample data;
the solid-color thumbnails are fixtures. Network and native storage behavior
are tested separately.

| Android 15 emulator | iPhone 17e simulator |
| --- | --- |
| [![Android walkthrough](revamp-android.jpg)](revamp-android.jpg) | [![iOS walkthrough](revamp-ios.jpg)](revamp-ios.jpg) |

## Device walkthrough

1. Open Photos. The header cloud icon opens backup status. With no rules,
   choose **Set up backup** or defer setup. Returning to Photos keeps the current view.
2. Choose **Backup → Add backup**, a source, a destination and a schedule.
   Save and inspect the preview. Cancel before upload or choose **Start backup**.
   During comparison, check the verified count. During upload, expand **View
   activity**. Pause and resume. Inspect the destination using **Open in Drive**.
3. Open a photo and swipe across phone and server items. Pinch immediately to
   zoom and pan, then return to the fitted size to page again. Swipe up for
   details or down to close. Phone items use device favorites, system sharing,
   album backup and a separate phone trash confirmation. Cloud links and
   Nextcloud deletion are available only for cloud items.
4. Open Albums. Expand **Albums** and **On this device** separately. Each count
   and grid should show only its own section. Return, create a Nextcloud album and
   add an existing image. Use the image menu to choose its cover on this device.
5. Open Drive, choose **View options → Grid view**, navigate into a folder,
   and use **All files** to return. Save an original offline. Disconnect, visit
   **Offline files**, reconnect and retry. Check that the selected layout survives reopening.
6. In Settings, check server usage, adjust appearance or photo density, then
   use **Reconnect**. A different owner must be rejected. Sign out only when
   intentionally clearing local data.
7. On disposable photos, review **Free up space**. Check the age, large-video
   and favorite filters when available. Cancel the system confirmation. Verify
   changes to either copy block removal. A single photo offers separate deletion
   choices only if its current phone source and server copy can be identified.

## Automated coverage

| Journey | Validation |
| --- | --- |
| Login, cancellation, reconnect and sign-out | `test/app_test.dart`, `test/revamp_journey_test.dart`, `test/signout_wipe_test.dart` |
| Mixed phone and server viewer, details and dismissal | `test/features/phone/phone_ui_test.dart`, `test/revamp_journey_test.dart` |
| Playback bookmarks and layout persistence | `test/revamp_journey_test.dart` (session restart, changed revision, sign-out) |
| Albums, Drive and offline recovery | `test/features/albums`, `test/drive_navigation_test.dart`, `test/local_cache_test.dart`, `test/revamp_journey_test.dart` |
| Backup setup, comparison, retries and status | `test/features/backup`, including a fresh 10,000-file reconciliation using generated files |
| Verified cleanup, changed originals and cancellation | `test/features/backup/phone_removal_test.dart`, `test/features/backup/backup_progress_ui_test.dart` |
| Large library and resumable offsets | Sorting 100,000 generated entries; mocked DAV resume past 5 GiB without allocating a 5 GiB buffer |
| System integration | Android instrumentation (notification and service lifecycle, locks and SQLite); Flutter mobile driver on Android and iOS (nested Drive and cache reopen); seeded PhotoKit export and unchanged repeat on iOS |
| Live Nextcloud | `test/live_backup_journey_test.dart`: fresh journal, interrupted verification, original upload, 13 MiB chunked file and downloaded checksum, repeat run, storage and album membership |

## Reproduce

```sh
flutter analyze
flutter test --dart-define=CAPTURE_UI=true --dart-define=LARGE_LIBRARY=true
NCLOUD_SCREENSHOTS="build/validation/$PLATFORM" flutter drive -d "$DEVICE_ID" \
  --target=integration_test/experience.dart --driver=test_driver/experience.dart
```

Set `PLATFORM` and `DEVICE_ID` first. The UI driver traverses Photos,
backup activity, Albums, Drive grid, Settings and reconnect without using a real
account. Native fixture setup and permission seeding are in `.github/workflows/build.yml`.

For the opt-in live journey, use a disposable Nextcloud 32 instance on
`127.0.0.1:18081`, enable Photos, and supply `NCLOUD_JOURNEY_PASSWORD` for its
`journey` user. Run `flutter test test/live_backup_journey_test.dart`. It creates
a unique folder and album, so repeat runs do not overwrite one another.

For system video playback, seed a test phone or simulator with a 24-second
H.264 MP4 named `ncloud-playback-probe.mp4`. Give the fixture photo and video
access. Build `integration_test/media_playback.dart` as the target and connect
`test_driver/media_playback.dart` as the Flutter driver. It checks the native
playback clock, pause, mute, seek and resume, then repeats with a temporary
copy. It does not change favorites or remove any library assets.

Real-device iCloud downloads, background scheduling and task termination,
VoiceOver/TalkBack speech and long video playback require a device pass. The
simulator and generated-data checks do not measure production frame rate,
real-world upload throughput or physical space reclaimed.
