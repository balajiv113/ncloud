# Account-level backup design

Status: draft for review. Nothing here is implemented yet.

## Model

- **Source:** anything that can list and read media: the phone library, a
  signed-in account, or an imported archive (for example, a Google Takeout ZIP).
- **Target:** anything that can store media: the phone (download), a signed-in
  account (upload), or an account that accepts uploads.
- **Rule:** one backup rule connects one source to one target, with its own
  schedule, filters (albums, date range), and state. A rule names its source and
  target by account key, never by provider type, so two accounts of the same
  type are distinct.
- **Engine:** one backup engine runs rules. Each rule keeps its own journal,
  so an account's backup state never leaks into another account's.

## Source and target matrix

| From \ To | Phone | Account | Notes |
|---|---|---|---|
| Phone | n/a | Yes | The main case today. |
| Account | Yes | Yes | Account to account copies bytes through the device (download, then upload). |
| Archive | No | Yes | Takeout ZIPs are read-only sources. |

Account to phone downloads originals to the device. Archive to phone is not
needed.

## Backup-only providers

Some providers cannot be browsed (Google Photos without Picker access, and
Snapchat, which has no public media API). They are modeled as **archive
sources**: the user exports from the provider, then imports the export file
into a rule. The app reads the archive and uploads its media to a target
account.

Capability flags decide this. A provider sets `browse: false, archive: true`
and only appears as a source in backup rules.

## Dedupe and idempotence

- Each rule records the server IDs and content keys it has already transferred.
- Re-running a rule never uploads the same item twice.
- Items that already exist on the target are skipped by content key
  (provisional: name, size, capture time, until checksums are available).

## Decisions

1. **Account to phone** is supported, and it only runs when a rule is set up
   that way. Phone storage use is accepted.
2. **Google Photos and Snapchat imports are prepared locally.** Select all
   parts of a Google Takeout export together, or select a Snapchat Memories
   ZIP with its media and `memories_history.json`. A link history alone is
   insufficient. Choose a destination and options in backup setup. The app
   matches metadata before flattening year and album folders directly into
   that destination. It embeds dates and coordinates where supported and writes
   XMP companions otherwise. The normal folder backup uploads the prepared
   files, never the input ZIPs or JSON. Photo export is one source in backup
   setup. Imports are excluded from scheduling and batch backup. Success frees
   the prepared media, while unfinished jobs retain it for retry. Removing the
   import clears its history and date report. Older saved ZIPs keep their reader.
3. **Target folder:** each rule chooses where its files go on the target. The
   default is the target account's photo root. A rule can pick another folder,
   such as `Backups/Phone`.
4. **Cleanup checks can continue while browsing.** Return to the backup
   screen to cancel the check or review its results. The check is read-only
   and lives in memory. iOS limits execution while the app is backgrounded.
   Removal requires confirmation and a fresh check of each batch before the
   system trash prompt.
5. **Remove from device after upload** is off by default. Enable it separately
   for an Android gallery or iOS Photos backup. Only newly uploaded originals
   (including favorites) are eligible after a successful run. nCloud verifies
   the upload receipts and current phone files before sending them to system
   trash, without an extra review screen. Background runs wait for the app to
   return to the foreground for any required device confirmations. Declining
   leaves the remaining files on the device.
