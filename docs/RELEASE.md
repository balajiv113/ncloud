# Store release

## Release process

1. **Change.** Open a pull request. If users will notice the change, update
   `WHATS_NEW.md` in it. The title is what beta testers read.
2. **Beta.** Merge. Once **Build and test** passes, `main` goes to the public
   TestFlight link and Play open testing with the next patch version and a new
   build number. Anyone can join; nobody needs an invitation.
3. **Check.** Install the beta over the store version on a real iPhone and Android
   phone. Try sign-in, Photos, Albums, Drive, one upload and one backup.
4. **Prepare.** Read `WHATS_NEW.md` once more. Confirm the demo server and the
   `reviewer` login work from outside your network: both stores use them.
5. **Release.** On `main`, open **Actions → Publish to stores → Run workflow** and
   choose the version bump and the stores.
6. **Review.** Both stores review every update. It goes live when approved, or
   waits for **Publish** if Managed publishing is on in Play Console.
7. **Follow up.** Watch crashes and reviews for a few days. The next change
   replaces the text in `WHATS_NEW.md`.

| Bump | Use it for | From 1.0.1 |
| --- | --- | --- |
| patch | Fixes and small improvements | 1.0.2 |
| minor | New features | 1.1.0 |
| major | A redesign, or changes people must prepare for | 2.0.0 |

The workflow raises the version, builds the latest `main`, sends it to the chosen
stores, then tags the commit and creates the GitHub Release. Those releases are
the changelog. Never create `vX.Y.Z` tags or edit the version by hand;
`vX.Y.Z-preview.N` tags are ignored.

**If something goes wrong**

- One store failed: use **Re-run failed jobs**, which keeps the version. The tag
  is only created once every chosen store has succeeded.
- A store rejected it: fix the cause. If the app itself must change, release a new
  patch version. The live version stays available.
- A bad version is live: stores cannot go back. Release a fix as a new patch, and
  ask Apple for an expedited review if it is serious.
- Releasing the same changes to the other store later: tick **Allow the last
  What's new text again**.

## What's new

`WHATS_NEW.md` is the only source for the App Store and Play text and the GitHub
Release. Use these sections in this order and leave out empty ones:

```markdown
## New

- Shared with you: albums other people share now have their own section

## Improved

- Large videos continue where they stopped after a lost connection

## Fixed

- Album covers no longer go missing after a refresh
```

- Write what people can now do or what works again, in plain words. No class
  names, ticket numbers or server internals.
- One line for each change, at most 100 characters, most important first, without
  a final full stop. No links, emoji or formatting.
- At most 500 characters in total, which is Google Play's limit.
- Mention a server type only when the change is limited to it.
- Do not list work users cannot see. If there is nothing else, use
  "Small fixes and stability improvements" under **Fixed**.

`python3 tool/whats_new.py` checks the format and prints the store text. Pull
requests run it too, and a release stops if the text is unchanged since the last one.

Beta testers see the pull request title instead, on both stores.

## Open testing

- Both stores review betas before testers get them. Apple mainly reviews the first
  build of each version. If a newer build arrives during that review, it takes over
  and the older one expires.
- Anyone can install a beta, so `main` must always be fit for the public.
- Someone who joined gets every later beta, and store releases when those are newer.

## One-time setup

Credentials live in the `store-release` GitHub environment, readable only from
`main` and `v*` tags. Anyone who can push a `v*` tag can use them, so limit
write access to the repository.

### Apple

1. In [Identifiers](https://developer.apple.com/account/resources/identifiers/list),
   register the App ID `app.ncloud.ncloud`.
2. In [App Store Connect](https://appstoreconnect.apple.com/apps) accept any
   pending agreements and create the app with that bundle ID.
3. Under **Users and Access → Integrations → App Store Connect API**, create a
   team key with the **Admin** role, which cloud signing needs. Download the
   `.p8` (only offered once). Note the key ID and issuer ID. The team ID is on
   the developer account's Membership page.
4. Run `bash tool/setup_release.sh ios`.
5. In TestFlight, fill in **Test Information**: description, feedback email, review
   contact and the demo login. Create an external group named `Public beta` and turn
   on its public link. For another name, set the repository variable
   `TESTFLIGHT_GROUP`.
6. Before the first release, complete the listing, screenshots, privacy,
   age rating, price and review account in App Store Connect.

No certificate or profile is needed: Apple holds the distribution certificate.

### Google Play

1. In Google Cloud, enable the **Google Play Android Developer API**, create a
   service account and download a JSON key for it.
2. In Play Console **Users and permissions**, invite the service account's email
   for nCloud with permission to view app information and release to testing
   tracks and production.
3. Run `bash tool/setup_release.sh android` with the existing upload keystore.
4. Under **Testing → Open testing**, choose the countries and enter a feedback
   address. Betas go to this track; set the repository variable
   `PLAY_TESTING_TRACK` to use another, such as `alpha` for closed testing. If the
   default listing language is not `en-US`, set `PLAY_LANGUAGE`.

## Building by hand

Use a clean checkout of the tested commit. Keep the application ID
`app.ncloud.ncloud` on upgrades. Use a new, increasing build number for each
upload. The workflow numbers builds from 10101 upwards.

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
`NCLOUD_KEY_PASSWORD`. Run `bash tool/build_store.sh android BUILD_NUMBER VERSION`.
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

On a Mac, set `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_PATH`
(absolute path to the `.p8`, outside the checkout). Run
`bash tool/build_store.sh ios BUILD_NUMBER VERSION` and upload
`build/ios/ipa/ncloud.ipa` with Transporter.
Use TestFlight for device testing; the unsigned CI app is not an installer.

## Listing and review

- Name on both stores: **nCloud - Photos & Files** (plain "nCloud" is taken on
  the App Store). Suggested App Store subtitle: **Own your photos**. Short description: **Browse, import and back up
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
