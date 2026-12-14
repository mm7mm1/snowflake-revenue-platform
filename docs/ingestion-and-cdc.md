# Ingestion and CDC in Snowflake

How spec sections 3.1-3.3 and 3.7 are implemented natively in Snowflake. Code lives in
`snowflake/migrations/`; operational scripts in `snowflake/operations/`. Nothing here has been
executed against a Snowflake account: the SQL is validated offline only (sqlfluff, see
[snowflake-deployment.md](snowflake-deployment.md#offline-validation)).

## Objects

| Object | Migration | Notes |
|--------|-----------|-------|
| `RAW.FF_JSONL_AS_TEXT`, `RAW.FF_CRM_CSV`, `RAW.FF_FX_CSV` | V001 | JSON Lines are read as CSV with `FIELD_DELIMITER = NONE`, one line = one `RAW_LINE` value |
| `RAW.LANDING_STAGE` | V002 | external stage on `SRP_<ENV>_GCS_INT`, directory table enabled |
| RAW tables | V003 | `RAW.CRM_ACCOUNTS` with `ENABLE_SCHEMA_EVOLUTION = TRUE` |
| CLEAN, QUARANTINE tables | V004 | per spec 3.2 |
| OPS tables | V005 | spec 3.3 plus `TASK_GRAPH_RUNS`, `CDC_LOCKS`, transient CDC buffers, `CDC_RUNS.ERROR_MESSAGE` |
| `OPS.STRM_RAW_*` | V006 | append-only streams, one consumer each |
| `OPS.UDF_PARSE_UTC_TS` | V007 | strict `YYYY-MM-DDTHH:MI:SSZ` parser |
| `OPS.SP_LOAD_SOURCE`, `OPS.SP_LOAD_REFERENCE_DAILY` | V008 | COPY + audit |
| `OPS.SP_CDC_BILLING_EVENTS`, `OPS.SP_CDC_PRODUCT_USAGE_EVENTS` | V009, V010 | rules 1-6 |
| `OPS.SP_RECORD_TASK_GRAPH_RUN` | V011 | task graph finalizer |
| `OPS.SP_REPLAY_QUARANTINE` | V012 | replay through RAW and the stream |
| tasks | V013 | created suspended |
| change tracking for the dynamic table | V014 | see below |
| `SRP_<ENV>_GCS_NOTIFY_INT`, `RAW.PIPE_PRODUCT_USAGE` | optional/V101, V102 | Snowpipe, deployed only with `--with-snowpipe` |

Ownership: procedures, tables and streams belong to `SRP_<ENV>_OWNER` and run with owner's
rights. Tasks belong to `SRP_<ENV>_INGEST`, the only role with `EXECUTE TASK`; they call the
procedures through `USAGE` granted to the database role `RAW_RW`. All tasks run on
`SRP_<ENV>_INGEST_WH`, so the resource monitor caps them.

## Schedules (spec 3.7)

| Task | Trigger | Body |
|------|---------|------|
| `T_INGEST_BILLING_ROOT` | cron `5 * * * * UTC` | `SP_LOAD_SOURCE('billing')` |
| `T_CDC_BILLING` | after the root | `SP_CDC_BILLING_EVENTS()` |
| `T_FINALIZE_BILLING` | finalizer of the root | writes `OPS.TASK_GRAPH_RUNS` |
| `T_CDC_USAGE` | `SYSTEM$STREAM_HAS_DATA`, at most every 900 s | `SP_CDC_PRODUCT_USAGE_EVENTS()` |
| `T_INGEST_REFERENCE_DAILY` | cron `30 6 * * * UTC` | `SP_LOAD_REFERENCE_DAILY()` (CRM, then FX) |

Roots use `OVERLAP_POLICY = NO_OVERLAP`, `SUSPEND_TASK_AFTER_NUM_FAILURES = 3`,
`TASK_AUTO_RETRY_ATTEMPTS = 2` and a 30 minute task timeout. Usage files reach RAW through the
optional pipe; without it, `CALL OPS.SP_LOAD_SOURCE('usage')` loads them in bulk.

## Loading (`OPS.SP_LOAD_SOURCE`)

1. Insert a `RUNNING` row in `OPS.INGESTION_BATCHES`, refresh the stage directory for the
   source's subpath (outside the transaction: `LIST` is not allowed in owner's rights
   procedures, the directory table replaces it).
2. In one transaction: `COPY INTO` with a transformation that adds `METADATA$FILENAME`,
   `METADATA$FILE_ROW_NUMBER`, `METADATA$FILE_CONTENT_KEY`, `METADATA$FILE_LAST_MODIFIED`,
   `METADATA$START_SCAN_TIME` and the batch id; `ON_ERROR = SKIP_FILE`. One
   `OPS.FILE_LOAD_AUDIT` row per file from the COPY result (`LOADED` / `LOAD_FAILED`), plus
   `SKIPPED_ALREADY_LOADED` for files in the directory that COPY skipped because of its load
   metadata. Batch status `SUCCEEDED`, or `PARTIAL` with `ERROR_CLASS = LOAD_FAILED` when a
   file failed. Commit.
3. On error: rollback, batch `FAILED`, re-raise (the task run fails).

Because JSON is loaded as text, an invalid JSON line never fails a file; it is quarantined by
CDC. A file fails only when it cannot be read at all (for example a corrupt gzip). CRM uses
`MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE` with `INCLUDE_METADATA`; a new trailing column such
as `customer_tier` is added by schema evolution (one change per COPY, owner privileges).
Backfills pass a date range (at most 92 days) and optionally `FORCE`, see
`snowflake/operations/backfill_date_range.sql`.

## CDC (spec 3.2 rules 1-6)

One explicit transaction per call:

| Step | Statement |
|------|-----------|
| serialise | `UPDATE OPS.CDC_LOCKS` row of the source (first statement, row lock) |
| rule 1 | the only read of the stream: one `INSERT` into the transient buffer |
| rule 2 | `TRY_PARSE_JSON(RAW_LINE)` NULL -> `INVALID_JSON` |
| rule 3 | contract checks collected into `ERROR_DETAIL` -> `CONTRACT_VIOLATION` |
| rule 4 | `ROW_NUMBER()` per `EVENT_ID` by `(_INGESTED_AT, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)` |
| rule 5 | later copy with another hash than the first copy, or first copy whose `EVENT_ID` is in CLEAN with another hash -> `PAYLOAD_CONFLICT`; insert-only `MERGE` |
| quarantine | `INSERT ... WHERE NOT EXISTS` on `(ERROR_CODE, _LOAD_BATCH_ID, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)` |
| rule 6 | `OPS.CDC_RUNS` row (`ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED`), buffer cleanup, `COMMIT` |

On error the procedure rolls back (CLEAN, QUARANTINE, audit and the stream offset together),
writes a `FAILED` `CDC_RUNS` row with `ERROR_MESSAGE` outside the transaction and re-raises.

Contract checks mirror `src/srp/local/contract.py`: required keys (`supersedes_event_id` must
be present, `null` allowed), known `event_type` / `event_name`, strict UTC timestamps,
currency, positive quantities, integer amounts, positive refund amount. Integer means a JSON
integer literal (`TYPEOF = 'INTEGER'`), so `4900.0` is rejected; that `PARSE_JSON` keeps an
integral decimal literal as `DECIMAL` is assumed, not verified. Error codes match the local
simulation; `ERROR_DETAIL` wording differs.

## Delivery guarantees

- **At-least-once delivery into RAW.** A file can be loaded more than once: re-delivered under
  a new name, reloaded with `FORCE` or `LOAD_UNCERTAIN_FILES` (load metadata expires after 64
  days), loaded by both Snowpipe and a bulk backfill (their metadata is independent), or
  replayed from quarantine. RAW therefore holds duplicates by design.
- **Idempotent effect in CLEAN.** CLEAN is keyed by `EVENT_ID`; the `MERGE` only inserts and
  keeps the first copy. Re-processing any RAW row again (retry, replay, stale stream recovery
  with `SHOW_INITIAL_ROWS`) changes nothing in CLEAN, and quarantine inserts are deduplicated.
- **Atomic offset advance.** The stream offset moves only when the CDC transaction commits,
  together with CLEAN, QUARANTINE and `CDC_RUNS`. A failure leaves all of them unchanged.
- **Not guaranteed.** There is no end-to-end exactly-once claim. Loading and CDC are separate
  transactions, so RAW can be ahead of CLEAN for up to one schedule interval (or longer while
  a task is suspended). The first copy of an event wins, which is the first delivered, not
  necessarily the correct one; conflicting later copies wait in quarantine for a decision.
  Within a file, order is the file row number; across files only `(_INGESTED_AT, file name)`.
  Files deleted from the bucket before loading (90 day lifecycle) are lost.

## Watermark race

dbt reads CLEAN incrementally by `_CDC_PROCESSED_AT`. Without serialisation, batch A could
take timestamp T1, batch B T2 > T1, B commit first, dbt record T2 as its watermark, and A then
commit rows stamped T1 < T2 that dbt never reads. The lock row prevents this: B blocks on the
`CDC_LOCKS` update until A commits, and takes its timestamp only after acquiring the lock, so
commit order equals timestamp order per source. Residual assumption: `CURRENT_TIMESTAMP()` is
monotonic across Snowflake's service nodes; a short dbt lookback window covers clock skew.

## Change tracking for the dynamic table

`MARTS.MART_DUNNING_QUEUE` (dbt dynamic table) reads `CLEAN.BILLING_EVENTS` and `RAW.FX_RATES`.
Incremental refresh needs change tracking on every base table, and Snowflake enables it
automatically only when the dynamic table's owner also owns the base table. These tables
belong to `SRP_<ENV>_OWNER` while the dynamic table belongs to `SRP_<ENV>_TRANSFORMER`, so V014
sets `CHANGE_TRACKING = TRUE`. Cost: hidden change-tracking metadata adds a little storage per
changed row; on these append-only tables the overhead is small. The RAW event tables also have
change tracking for their streams.

## Unverified behaviour

- `METADATA$FILE_LAST_MODIFIED` is `TIMESTAMP_NTZ`; treating it as UTC is an assumption.
- COPY inside an explicit transaction: load metadata is assumed to roll back with the
  transaction, so a rolled-back file is loaded again on retry.
- Whether the finalizer runs when the root task itself fails.
- `LAST_QUERY_ID()` inside owner's rights procedures to `RESULT_SCAN` the COPY output.
