# Runbook: failed load

**Detection:** `OPS.INGESTION_BATCHES.STATUS` is `FAILED` (procedure error) or `PARTIAL`
(some files failed); `T_INGEST_BILLING_ROOT` or `T_INGEST_REFERENCE_DAILY` failed in
`TASK_HISTORY`; freshness SLO missed. Query: `snowflake/monitoring/failed_batches.sql`.

**Impact:** new data stops at RAW; CLEAN and the marts go stale. Nothing is lost: files stay in
the bucket for 90 days and a FAILED batch rolled back completely.

## Diagnose

1. `snow sql -f snowflake/operations/task_failures.sql -D env=DEV`: error message and query id.
2. `ERROR_MESSAGE` of the batch:
   - stage or integration errors (`not authorized`, `Failed to access remote file`): the GCS
     service account of `SRP_<ENV>_GCS_INT` lost access, or the bucket name changed;
   - `Statement reached its statement or warehouse timeout`: the batch stayed `RUNNING`; a very
     large backlog or warehouse queueing;
   - warehouse suspended by the resource monitor: [credit-quota-reached](credit-quota-reached.md).
3. `PARTIAL`: one or more files `LOAD_FAILED`: continue with [corrupt-file](corrupt-file.md).

## Fix

- Access: restore the bucket IAM binding for the integration's service account (Terraform
  `gcs_landing`), then rerun.
- Rerun the load, which is idempotent (load metadata skips loaded files):
  `CALL OPS.SP_LOAD_SOURCE('billing');` as `SRP_<ENV>_INGEST`, then
  `CALL OPS.SP_CDC_BILLING_EVENTS();`. Or wait for the next hourly run.
- Batch stuck in `RUNNING` after a timeout: set it to `FAILED` by hand with an
  `ERROR_MESSAGE` explaining why; the data side rolled back.

## Verify

`freshness_by_source.sql` back within target; the latest batch `SUCCEEDED`; no `LOAD_FAILED`
file without a later `LOADED` row in `failed_batches.sql`.
