# Store release

Use a clean checkout of the tested commit. Keep the application ID
`app.ncloud.ncloud` on upgrades. Set the marketing version in `pubspec.yaml`
and use a new, increasing build number for each upload.

## Automated store checks

Run `bash tool/check_stores.sh` at the Flutter project root. The script fetches
the pinned [App Store Compliance Guard](https://github.com/mjmirza/app-store-compliance)
revision in a temporary folder, runs it unchanged and returns its exit code. No
hooks are installed. Review the pin before each release for new requirements.
The guard always reminds dual-platform projects about Apple's age rating and
Google's closed testing. Those are console tasks, not automated approvals.
The deadline calendar is informational and depends on distribution territories.

After building iOS, run `bash tool/check_stores.sh build/ios/iphoneos/Runner.app`
and repeat against the signed archive's `Products/Applications/Runner.app`.
Runner's final build phase removes empty accessed-API arrays only in the known
resource bundles in `ios/validate_manifests.py`, before signing. Review SDK
changes for new required-reason API usage when upgrading. Review the Xcode
privacy report and re-evaluate `ITSAppUsesNonExemptEncryption` if the app's
encryption changes. The current build uses standard transport encryption,
platform credential storage and checksums, with no custom content encryption.

## Android

Use Java 17 and Flutter 3.50.1. Configure Play App Signing in Play Console.
In the build environment set `NCLOUD_UPLOAD_KEYSTORE` (absolute path outside
the checkout), `NCLOUD_STORE_PASSWORD`, `NCLOUD_UPLOAD_ALIAS` and
`NCLOUD_KEY_PASSWORD`. Run `bash tool/build_store.sh android BUILD_NUMBER`.
Use `build/app/outputs/bundle/release/app-release.aab` for internal testing.
Without an upload signer the plain `flutter build appbundle` command is for
build validation only. The private APK preview uses a different development
signature and cannot be assumed to upgrade to a Play-signed install.
Run `python3 tool/check_android_alignment.py build/app/outputs/bundle/release/app-release.aab`
to verify every 64-bit library's ELF load segments. Test on a 16 KB page-size
device or emulator before production.

**Play permission declaration:** nCloud is a gallery and backup client. Users
browse their media timeline, organize device photos and videos, and schedule
backups that include new originals. One-time picker grants cannot enumerate
that changing collection. Users may limit access or use Drive → Upload photos
and videos without granting library access. Photo location permission preserves
embedded location data; no live GPS permission is requested. Show both flows
and the user-visible data-sync notification in the review recording.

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
- Set the [privacy policy](https://balajiv113.github.io/ncloud/privacy-policy/)
  and [support](https://balajiv113.github.io/ncloud/) URLs in the stores. The
  Pages workflow publishes only the two generated HTML pages. Verify both
  URLs and enter the publisher's contact information before submitting.
  Review the final app and SDK disclosures in App Store Connect and Play Data
  Safety. Document broad photo/video access for continuous gallery browsing,
  folder-based backup, selected access and user-requested trash operations.
  Explain Android data-sync foreground service usage and iOS background processing.
  Include the optional third-party map tiles in the review.
- Complete the age-rating questionnaire in App Store Connect. For a personal
  Play account created after November 13, 2023, verify the closed-testing
  requirement in Play Console (at least 12 testers continuously opted in for
  14 days before applying for production access).
- Capture screenshots with non-personal media. Verify clean installation and an
  upgrade using the same distribution signer. Check retained account, backup
  receipts, schedule, offline files and preferences. Use the [device walkthrough](REVAMP_VALIDATION.md).
- On physical Android and iOS devices, run an overnight scheduled backup, switch
  networks, lock the screen, interrupt a large upload and resume. Test limited
  Photos permissions and an iCloud-only original. Using disposable originals,
  check cancellation at the system trash prompt, remote changes, quota errors,
  and partial transfers. Test low storage during export preparation and cancel it.
  Verify downloaded cloud bytes and dates before widening the rollout.
