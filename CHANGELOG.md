# Changelog

## Unreleased

## 0.3.0

- Add a persistence adapter boundary and SQLite/MySQL metadata contracts. PostgreSQL remains the default.
- Reconcile interrupted archives without overlooking concurrent cancellation.
- Verify restored directory membership, file sizes and SHA-256 digests on readback.

- Reject missing or malformed SHA-256 values before downloading an archive.

- Stop oversized downloads before writing the excess chunk and require the receipt size and SHA-256 to match before restore.

- Persist the nightly failure limit and stop reason together. Honor the limit on restart even if an older worker left the stop reason unset.

## 0.2.2

- Support `charge(receipt, cursor_id: id)` to checkpoint a completed nightly step
  in the receipt verification transaction.

- Licensed under the MIT License.

## 0.2.1

- Limit each SQL statement during isolated restore to 60 seconds by default.
  The timeout is configurable and applies only within the restore transaction.
- Validate wrapped key length before unwrapping.
- Document JSONB normalization and how to use the receipt after rewrapping.
- Check the configured and connected test database before resetting the schema.

No archive format change or database migration is required.

## 0.2.0

The scheduling of an archive job moves into the engine, so every application
gets the same limits.

- `ArchiveRun` and a migration for `archive_runs`. The migration leaves an
  existing table as it is.
- `ArchiveEngine::ReplicationGuard`: says why bulk work must wait.
- `ArchiveEngine::NightlyRun`: the lease, pause, window, deadline, nightly
  budget, replication check and failure limit of a scheduled job. The
  application subclasses it and says when the window is open and which scopes
  to archive.

## 0.1.0

First version, taken from `reallyenglish-global/turtle@76d3729fd`.

- The nine engine files and the `ArchiveReceipt` and `ArchiveCheck` models are
  unchanged, with one exception: `ArchiveEngine::Store.new` now requires
  `application:`. It used to default to `'turtle'`.
- The migration creates `archive_receipts` and `archive_checks`. The
  `archive_runs` table and the `ArchiveRun` model stay in Turtle: they are the
  state of Turtle's nightly job, not part of an archive.
