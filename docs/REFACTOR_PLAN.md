# ncloud refactor plan

Goal: complete the whole refactor, with every test passing.

## Scope

1. **Provider capabilities.** Each source declares what it can do; the UI shows
   only what the active source supports. Status: done (`20b1a97`).
2. **Provider-neutral permissions.** Files carry delete, rename, and move flags
   instead of provider-specific codes. Status: done (`2e385f1`).
3. **Several accounts.** An account registry stores every signed-in account and
   the active one. Status: done (`1eb1d7b`, `08da6ae`).
4. **One controller per account.** Status: done (`b1f2923`).
5. **Combined timeline.** Merges every account's items newest-first and shows
   duplicates once. Status: merge and combined library done (`94f8930`,
   `3c442e5`); not yet shown in the app.
6. **Shell wiring.** The shell shows the combined timeline. Each action goes to
   the account that owns the photo. Status: not started.
7. **App-level phone and backup services shared by every account.** Status:
   listener lists done (`b6e7765`); services not yet moved out of `AppController`.
8. **Account-level backup with any-to-any rules.**
   - Phone → account, account → account, and account → phone (account → phone
     only when a rule is configured that way).
   - Each rule has its own source, target, schedule, filters, journal, and
     target folder (default: the target account's photo root).
   - Design: `docs/BACKUP_DESIGN.md` (`0798f19`, `1a115cf`). Status: design
     done; implementation not started.
9. **Backup-only sources through Google Takeout.** Takeout ZIPs are never
   uploaded as files; the photos and videos inside are imported as media.
   Covers Google Photos and Snapchat. Status: not started.
10. **Immich provider.** Tested against a local Immich server. Status: not
    started.
11. **Google Drive provider.** Status: blocked on Google Cloud OAuth
    credentials; public release needs Google's review.
12. **Google Photos via the Picker API.** Status: blocked on the same
    credentials.

## Verification for every step

- Full unit suite passes (`flutter test`).
- `flutter analyze` reports no issues.
- Format check passes.
- Device checks pass (iOS build, Android native tests, Dart driver).
