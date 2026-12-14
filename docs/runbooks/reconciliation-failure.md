# Runbook: reconciliation failure

**Detection:** `snowflake/monitoring/reconciliation_raw_clean.sql` reports
`UNEXPLAINED_IDS > 0` or `CLEAN_IDS_MISSING_IN_RAW > 0`; a dbt reconciliation test fails; a
`CDC_RUNS` row breaks `ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED`.

**Impact:** CLEAN may be missing events (revenue understated) or contain events of unknown
origin. Treat as a correctness incident; marts built on it are suspect.

## Diagnose

1. Re-run the query; `PENDING_IN_STREAM` explains ids loaded but not yet processed. Wait one
   CDC cycle if the difference is only pending.
2. Unexplained ids in RAW but not in CLEAN or quarantine:
   - the stream missed rows: stream recreated without `SHOW_INITIAL_ROWS`, RAW table swapped or
     restored without recreating the stream;
   - rows inserted into RAW outside the pipeline before the stream existed.
   List them by changing the final select to return `r.event_id` where all three joins are NULL.
3. CLEAN ids missing in RAW: manual inserts into CLEAN, or RAW restored to an earlier point.
4. Check `OPS.SCHEMA_MIGRATIONS` and the query history for recent manual changes.

## Fix

- Missing in CLEAN: full idempotent reprocess,
  `snow sql -f snowflake/operations/stream_recovery.sql -D env=DEV -D source=<source>`, which
  only adds what is missing.
- Unknown rows in CLEAN: restore CLEAN from Time Travel within 1 day ([recovery](../recovery.md)),
  or rebuild CLEAN from RAW in a clone, validate, and swap.
- Then rebuild the dependent dbt models (`--full-refresh` for incremental models).

## Verify

Reconciliation returns zero unexplained ids for both sources; dbt reconciliation tests pass.
