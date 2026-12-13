# ncloud refactor plan

> **Historical plan.** The current app uses a single Nextcloud session for
> startup, browsing and backup. The multi-account screens, combined timeline
> and signed-out phone library described below have been retired. Provider
> implementations remain separate from the app.

Google Drive and Google Photos are out of scope (removed at the user's request).

## Status

| # | Item | Status | Evidence |
|---|------|--------|----------|
| 1 | Provider capabilities; UI shows only what the active source supports | Done | `20b1a97`, `capabilities` tests |
| 2 | Provider-neutral file permissions (delete, rename, move) | Done | `2e385f1` |
| 3 | Several accounts in an account registry | Done | `1eb1d7b`, `08da6ae`, `account_registry_test` |
| 4 | One controller per account | Done | `b1f2923`, `account_controllers_test` |
| 5 | Combined timeline across accounts, duplicates shown once | Done | `94f8930`, `3c442e5`, `merged_timeline_test`, `combined_library_test` |
| 6 | Shell routes open, favorite, share, delete to the owning account | Done (iOS Simulator) | `4a7510d`, `20f951b`, `e74b081`. On `second-1.png` / `second-2.png` of the second account: open from the timeline and favorite changed only that account's server (`second-1.png` 0→1, first account's `seed-1.png` unchanged); delete removed `second-2.png` from the second account's server only; share: Save Image added a 400×300 PNG to the simulator library (asset count 6→7, `IMG_0007.PNG`), which is the photo shared |
| 7 | Device-level phone library and backup services shared by accounts | Done | `25f9107`, `device_services_test`; app startup passes them (`9f813ce`) |
| 8 | Account-level backup with any-to-any rules | Done | Routing `a83e011`; account-to-account `4d65ae8`; account-to-device `c0e87f7`; end-to-end test `e3012a3` |
| 9 | Takeout exports as backup sources, imported as media, never uploaded as files | Done (iOS Simulator + live server) | Reader `f08fc41`, upload and route `093951c`, picker `660e97f`, same-name fix `b834074`, folder creation and live test `8e8eaf8`, preview and kept copy `9ab20fd`, account switch `baa3f86`, rule delete `e74b081`. Device: picker imported `takeout-test.zip`; the app's Back up put `IMG.png` and `IMG (2).png` under `Imports/Takeout 2026-11-28/` on the first account's server; no metadata file was uploaded |
| 10 | Immich provider, tested against a server | Done: adapter, sign-in in app, and combined timeline verified on the iOS Simulator | Client `73a60eb`, adapter `21e35d2`, routing and sign-in `ffe562c`. Device: signed in as Admin at `https://localhost:2284`, Immich photos shown in the combined timeline |

## Known gaps

- Immich: folders, sharing, people, maps, trash and browser sign-in are not
  supported and are reported as unsupported in its capabilities.
- Takeout: same-named files from different albums are kept apart as
  `IMG (2).jpg` (`b834074`).

## Verification for every step

- Full unit suite passes (`flutter test`).
- `flutter analyze` reports no issues.
- Format check passes.
- Device checks pass (iOS build, Android native tests, Dart driver).

## Final verification

Checked against the recorded evidence above:

- Suite: `flutter test` reports `+936 ~10: All other tests passed!` (the `~10`
  are skipped live tests that need a server).
- `flutter analyze`: no issues. Format check: passes.
- Device (iOS Simulator, two accounts): timeline, previews, favorite, delete,
  open, share, Takeout picker import, Immich sign-in. All recorded above.
- Live server: Takeout import into Nextcloud (`test/live_takeout_test.dart`, `LIVE_TAKEOUT=true`).

Limits that remain:

- Android (emulator `ncloud_test`, API 35, two accounts signed in through a
  test CA added to the emulator's Conscrypt store):
  - Thumbnails "Preview unavailable": cause found. The Takeout test files
    uploaded earlier have fake PNG bytes (`IMG.png` begins with the PNG
    signature and then text), so the server cannot make a preview. The
    server's preview request for them returns 404. Real images (`seed-*`,
    `second-*`) load. Not a client bug.
  - Open: verified. Opening `second-1.png` from the timeline shows the viewer
    ("4 of 224").
  - Favorite: verified. `second/second-1.png` 0→1; `second/second-3.png` and
    `ncloud-ci` `seed-1.png` unchanged.
  - Delete: verified. `second-3.png` removed from the second account's server;
    `ncloud-ci` `seed-1.png` still present.
  - Share: NOT verified. "Download original & share" launched the Android
    chooser (`ChooserActivity` in logcat), but the chooser process failed to
    start on the emulator and was killed. No completed share.
  - Takeout import: NOT verified. The Android document picker opens, but this
    emulator shows only Recent and no Downloads entry, so the staged
    `takeout-test.zip` (in `/sdcard/Download`) cannot be selected.
- Decision: Takeout rules are unsupported under an active Immich account.
  Immich has no folders, so an import needs a Nextcloud account to be active. Immich accounts still report folders, sharing, people, maps and trash as unsupported.
- Device checks used a temporary `Info.plist` file-sharing key to expose the
  test ZIP to the picker. It was reverted before each commit.

## Existing cloud copies

- During a backup run, each target folder is listed once with its stored
  checksums. A phone file whose SHA-1 matches a listed file is confirmed (size
  and etag) and recorded as already backed up, before any bytes are sent.
- A file with no stored SHA-1 goes through the upload check, which compares
  content after the upload attempt.
- Not done: a preview count of existing copies, and downloads to confirm files
  that have no stored SHA-1. Not yet run on a device.

## Accounts: removal and no-account start (iOS Simulator, verified)

- Remove an account that is not active: the account is removed, the active
  account stays active, and the server is unchanged.
- Remove the active account: the next saved account becomes active.
- Remove the last account: Settings shows "Accounts (0)" with the
  no-account message, and the Photos tab shows the phone's photos.
- A cold start with no accounts opens to the phone's photos, with no sign-in.
- Finding: on iOS, saved sign-ins survive an uninstall (they live in the
  keychain), so a reinstall does not give a clean first run. Remove accounts in
  the app to start clean.
- Not verified on Android for these steps.
