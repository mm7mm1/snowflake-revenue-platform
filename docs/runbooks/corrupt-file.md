# Runbook: corrupt file

**Detection:** `OPS.FILE_LOAD_AUDIT.STATUS = 'LOAD_FAILED'` with `FIRST_ERROR`; batch
`PARTIAL` with `ERROR_CLASS = LOAD_FAILED`; `snowflake/monitoring/failed_batches.sql`.

**Impact:** only that file is missing (`ON_ERROR = SKIP_FILE`); other files load normally.
Invalid JSON lines never cause this: they are loaded as text and quarantined by CDC
([quarantine-spike](quarantine-spike.md)). A file fails when it cannot be read as a whole, for
example a truncated gzip, a wrong encoding, or a CSV with broken quoting.

## Diagnose

1. File name and first error: `failed_batches.sql`, second result.
2. Inspect the object in the bucket (size, `Content-Encoding`, generation). Bucket versioning
   is on, so an overwritten file has older generations.
3. Decide with the source owner: re-delivery, or accept the loss.

## Fix

- Corrected file under the same name: load metadata blocks only successfully loaded files, so
  the next normal run is expected to retry it (unverified on an account). If it is not picked
  up (load metadata older than 64 days), use a backfill for its date:
  `snow sql -f snowflake/operations/backfill_date_range.sql -D env=DEV -D source=billing -D from_date=<d> -D to_date=<d> -D force=FALSE`.
- Corrected file under a new name: loads with the next run. Duplicate events are absorbed by
  the CDC `MERGE` on `EVENT_ID`.
- File will not be re-delivered: record the decision in the incident and move the object out
  of `landing/` (for example to a `rejected/` prefix). Until then every run retries it and
  marks its batch `PARTIAL` again. The audit rows stay as evidence.

## Verify

A later `LOADED` audit row for the file; `files_landed_vs_loaded.sql` shows no missing files.
