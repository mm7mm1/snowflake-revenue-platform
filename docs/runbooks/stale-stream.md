# Runbook: stale stream

**Detection:** `snowflake/operations/stream_staleness_check.sql` reports `STALE` or `WARN`
(stale within 3 days); a CDC run fails with a message that the stream is stale; CDC freshness
lags while loads succeed.

**Impact:** CDC for that source cannot run. RAW keeps loading; no data is lost while RAW is
intact.

**Cause:** the stream was not consumed for longer than the table's retention extended to
`MAX_DATA_EXTENSION_TIME_IN_DAYS` (14 days by default), typically because tasks stayed
suspended (cost windows) or a CDC task kept failing. The billing CDC consumes its stream every
hour even when empty; the usage task runs only when data arrives.

## Fix

Not stale yet (`WARN`): resume or run the consumer once, which moves the offset:
`CALL OPS.SP_CDC_BILLING_EVENTS();` or `CALL OPS.SP_CDC_PRODUCT_USAGE_EVENTS();`.

Stale: recreate the stream with `SHOW_INITIAL_ROWS = TRUE` and reprocess all of RAW once:

```bash
snow sql -f snowflake/operations/stream_recovery.sql -D env=DEV -D source=billing
snow sql -f snowflake/operations/resume_tasks.sql -D env=DEV
```

This is safe because the CDC is idempotent: CLEAN inserts only missing `EVENT_ID`s and
quarantine inserts skip keys already recorded. The script suspends the tasks first and
re-grants `SELECT` on the new stream. Cost: one full scan of the RAW table.

Do not recreate without `SHOW_INITIAL_ROWS` (rows loaded meanwhile would never be processed).

## Verify

The last `CDC_RUNS` row has `ROWS_READ` equal to the RAW row count and `STATUS = SUCCEEDED`;
`reconciliation_raw_clean.sql` shows no unexplained ids; the staleness check shows `OK`.

**Prevent:** suspend tasks for at most a few days, or run the CDC procedures once per week
during long pauses.
