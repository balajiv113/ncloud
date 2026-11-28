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

## Open decisions

1. Should account to phone downloads be supported in the first version, or only
   account to account and phone to account? Account to phone uses phone storage
   and can be large.
2. For archive sources, is a manual file import enough, or do you want the app
   to request and fetch the Takeout export itself? (Google does not offer an API
   for Takeout exports; the user always downloads the ZIP.)
3. Should a rule be allowed to write into a folder on the target, or always into
   the target's photo root?
