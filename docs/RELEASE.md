# Store release

Use a clean checkout of the tested commit. Keep the application ID
`app.ncloud.ncloud` on upgrades. Set the marketing version in `pubspec.yaml`
and use a new, increasing build number for each upload.

## Android

Use Java 17 and Flutter 3.50.1. Configure Play App Signing in Play Console.
In the build environment set `NCLOUD_UPLOAD_KEYSTORE` (absolute path outside
the checkout), `NCLOUD_STORE_PASSWORD`, `NCLOUD_UPLOAD_ALIAS` and
`NCLOUD_KEY_PASSWORD`. Run `bash tool/build_store.sh android BUILD_NUMBER`.
Use `build/app/outputs/bundle/release/app-release.aab` for internal testing.
Without an upload signer the plain `flutter build appbundle` command is for
build validation only. The private APK preview uses a different development
signature and cannot be assumed to upgrade to a Play-signed install.

## iOS

On a Mac with Apple Developer distribution set up, open `ios/Runner.xcworkspace`,
select the Runner team's signing settings and register the bundle identifier.
Run `bash tool/build_store.sh ios BUILD_NUMBER`. Upload the resulting IPA in
`build/ios/ipa` with Transporter or distribute the archive in Xcode Organizer.
Use TestFlight for device testing; the unsigned CI app is not an installer.

## Listing and review

- Suggested title: **nCloud**. Short description: **Browse, import and back up
  photos and files on your own Nextcloud server.** Explain that a separate
  HTTPS Nextcloud account is required. Provide a working review account on a
  disposable server containing sample media and no personal files.
- Publish [privacy](PRIVACY.txt) and [support](SUPPORT.md) at publicly reachable
  URLs with the publisher's contact details. Enter those URLs in both stores.
  Review the final app and SDK disclosures in App Store Connect and Play Data
  Safety. Document broad photo/video access for continuous gallery browsing,
  folder-based backup, selected access and user-requested trash operations.
  Explain Android data-sync foreground service usage and iOS background processing.
  Include the optional third-party map tiles in the review.
- Capture screenshots with non-personal media. Verify clean installation and an
  upgrade using the same distribution signer. Check retained account, backup
  receipts, schedule, offline files and preferences. Use the [device walkthrough](REVAMP_VALIDATION.md).
- On physical Android and iOS devices, run an overnight scheduled backup, switch
  networks, lock the screen, interrupt a large upload and resume. Test limited
  Photos permissions and an iCloud-only original. Using disposable originals,
  check cancellation at the system trash prompt, remote changes, quota errors,
  and partial transfers. Test low storage during export preparation and cancel it.
  Verify downloaded cloud bytes and dates before widening the rollout.
