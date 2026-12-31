---
type: Runbook
title: Backing up a store
description: What protects the data, what does not, and two tested ways to copy a bucket to a second store.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-31T00:00:00+00:00
---
# Backup

**This blueprint makes no backups.** Four servers and Object Lock protect against a failing disk or server and against
deleting locked versions. They don't protect against losing the cluster, all its disks, or the key in OpenBao: without that
key nobody can read the objects any more. Back up OpenBao separately.

## Two ways to copy a bucket

Both were tested between two stores in one test cluster on 31 December 2026.

| | `aws s3 sync` | [examples/backup/copy.sh](../examples/backup/README.md) |
|---|---|---|
| Current version of every object | kept | kept |
| Older versions | **lost** | kept, in the same order |
| Retention date | **replaced** by the default of the target bucket | kept |
| Legal hold | **lost** | kept |
| Your own metadata | **lost** | kept |
| Version ids and write times | new | new |
| Deleted objects | not copied | **current again** in the copy, because delete markers aren't copied |
| Repeating it | copies what changed | adds every version again |

Use `aws s3 sync` for a regular copy of the current state. Use `copy.sh` once, for example to move a store whose locks have
to stay.

- The copy is encrypted with the key of the second store.
- The locks hold in the copy too: its administrator can't delete a locked version there either.
- The copy stayed readable after the first store had been removed.
- Compare the copy before you rely on it, and try reading it back from time to time.

## Not tested

- Snapshots of the volumes, and restoring them.
- Copying back into the original store.
- Object names with spaces or other unusual characters.
- A bucket with more than 1,000 versions, a second cluster, or a store that is being written to while it is copied.
