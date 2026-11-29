# ncloud refactor plan

Google Drive and Google Photos are out of scope (removed at the user's request).

## Status

| # | Item | Status | Evidence |
|---|------|--------|----------|
| 1 | Provider capabilities; UI shows only what the active source supports | Done | `20b1a97`, `capabilities` tests |
| 2 | Provider-neutral file permissions (delete, rename, move) | Done | `2e385f1` |
| 3 | Several accounts in an account registry | Done | `1eb1d7b`, `08da6ae`, `account_registry_test` |
| 4 | One controller per account | Done | `b1f2923`, `account_controllers_test` |
| 5 | Combined timeline across accounts, duplicates shown once | Done | `94f8930`, `3c442e5`, `merged_timeline_test`, `combined_library_test` |
| 6 | Shell routes open, favorite, share, delete to the owning account | Partly verified | `4a7510d`, `20f951b`. Device-verified: two-account timeline, per-owner previews, bulk favorite on the owning account's server. Device-verified on second-account photos: favorite changed only `second-1.png` on the second account's server; delete removed `second-2.png` from the second account's server only; share opened the iOS share sheet for `second-1.png`. Open from the timeline opened `second-1.png` and its favorite changed only the second account's server |
| 7 | Device-level phone library and backup services shared by accounts | Done | `25f9107`, `device_services_test`; app startup passes them (`9f813ce`) |
| 8 | Account-level backup with any-to-any rules | Done | Routing `a83e011`; account-to-account `4d65ae8`; account-to-device `c0e87f7`; end-to-end test `e3012a3` |
| 9 | Takeout exports as backup sources, imported as media, never uploaded as files | Engine done; live import verified against Nextcloud (`test/live_takeout_test.dart`, `8e8eaf8`); in-app picker committed | Reader `f08fc41`, upload and route `093951c`, picker `660e97f`, `archive_rule_test`, `archive_upload_test`, `takeout_archive_test`. Picker not yet device-verified |
| 10 | Immich provider, tested against a server | Done: adapter, sign-in in app, and combined timeline verified on the iOS Simulator | Client `73a60eb`, adapter `21e35d2`, routing and sign-in `ffe562c`. Device: signed in as Admin at `https://localhost:2284`, Immich photos shown in the combined timeline |

## Known gaps

- Immich: folders, sharing, people, maps, trash and browser sign-in are not
  supported and are reported as unsupported in its capabilities.
- Takeout: same-named files from different albums are kept apart as
  `IMG (2).jpg` (`b834074`).
- Open, share and delete routing and the Takeout picker still need device
  verification.

## Verification for every step

- Full unit suite passes (`flutter test`).
- `flutter analyze` reports no issues.
- Format check passes.
- Device checks pass (iOS build, Android native tests, Dart driver).
