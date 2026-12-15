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
| RAW tables | V003 | event tables with nullable `_REPLAY_OF_QUARANTINE_ID`; `RAW.CRM_ACCOUNTS` columns added by the load procedure (managed evolution) |
| CLEAN, QUARANTINE tables | V004 | per spec 3.2: CLEAN carries `_LOAD_BATCH_ID` (usage also `_SOURCE_FILE_ROW_NUMBER`), quarantine carries `QUARANTINE_ID` |
| OPS tables | V005 | spec 3.3 plus `TASK_GRAPH_RUNS`, per-source `CDC_LOCK_*`, `SCHEMA_EVOLUTION_LOG`, `EVENT_RETRACTIONS`, `QUARANTINE_CORRECTIONS`, transient `LOAD_CANDIDATE_FILES` and CDC buffers |
| `OPS.STRM_RAW_*` | V006 | append-only streams, one consumer each |
| `OPS.UDF_*` | V007 | strict timestamp parser, contract gate predicates, `UDF_QUARANTINE_ID` |
| `OPS.SP_LOAD_SOURCE`, `OPS.SP_LOAD_REFERENCE_DAILY` | V008 | CRM schema evolution, COPY with per-file isolation, audit |
| `OPS.SP_CDC_BILLING_EVENTS`, `OPS.SP_CDC_PRODUCT_USAGE_EVENTS` | V009, V010 | rules 1-6 |
| `OPS.SP_RECORD_TASK_GRAPH_RUN` | V011 | task graph finalizer |
| `OPS.SP_REPLAY_QUARANTINE` | V012 | operator corrections replayed through RAW and the stream |
| tasks | V013 | created suspended |
| change tracking for the dynamic table | V014 | see below |
| `OPS.SP_RETRACT_EVENT` | V015 | operator retraction of a CLEAN row |
| `SRP_<ENV>_GCS_NOTIFY_INT`, `RAW.PIPE_PRODUCT_USAGE` | optional/V101, V102 | Snowpipe, deployed only with `--with-snowpipe` |

Ownership: procedures, tables and streams belong to `SRP_<ENV>_OWNER` and run with owner's
rights. Tasks belong to `SRP_<ENV>_INGEST`, the only role with `EXECUTE TASK`; they call the
routine procedures through `USAGE` that each migration grants to the database role `RAW_RW`.
Replay and retraction have no grant: only `SRP_<ENV>_OWNER` can call them. `RAW_RW` has no DML,
`TRUNCATE`, stage or file format privileges: every write happens inside the owner's rights
procedures ([security-rbac.md](security-rbac.md)). All tasks run on `SRP_<ENV>_INGEST_WH`, so
the resource monitor caps them.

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

1. Insert a `RUNNING` row in `OPS.INGESTION_BATCHES`; refresh the stage directory for the
   source's subpath (`LIST` is not allowed in owner's rights Snowflake Scripting, the
   directory table replaces it).
2. Select the files into `OPS.LOAD_CANDIDATE_FILES`. Scheduled runs take files with no
   `FILE_LOAD_AUDIT` row since their `LAST_MODIFIED` (new or re-delivered); a file that failed
   stays excluded until it is re-delivered or loaded with a date range, so a corrupt file is
   not retried every hour. Date-range runs (at most 92 days of `date=` partitions) take every
   file with `LOAD_UNCERTAIN_FILES` or `FORCE`. A name outside `[A-Za-z0-9=_./-]` cannot be put
   in a `FILES` list safely and is audited `LOAD_FAILED`.
3. CRM only, before the transaction (DDL commits implicitly): managed schema evolution, below.
4. In one transaction: one `COPY INTO ... FILES = (<up to 1000 names>) ON_ERROR =
   ABORT_STATEMENT` per chunk, with the metadata columns and the batch id. A chunk either loads
   completely or not at all. If it fails with a data error (SQLSTATE class 22), each of its
   files is copied alone; files that fail again are audited `LOAD_FAILED` with the error, the
   others load. A failed statement inside a transaction is rolled back on its own and the
   transaction stays open, so the batch still commits as one unit. One `FILE_LOAD_AUDIT` row
   per file (`LOADED`, `LOAD_FAILED`, or `SKIPPED_ALREADY_LOADED` for selected files that COPY
   skipped by its load metadata). Batch `SUCCEEDED`, or `PARTIAL` with `ERROR_CLASS =
   LOAD_FAILED`. Commit.
5. On any other error (privileges, warehouse, timeout, schema evolution): rollback, batch
   `FAILED`, re-raise (the task run fails).

Why not `ON_ERROR = SKIP_FILE`: the COPY documentation warns that `ON_ERROR` "might not work as
expected" when the target table has a stream and the files are CSV, and these JSON-as-text
loads are CSV loads into streamed tables. `ABORT_STATEMENT` (the bulk default) is all or
nothing per statement, so isolation is done by re-running COPY per file instead of trusting
`ON_ERROR`. Docs: [COPY INTO](https://docs.snowflake.com/en/sql-reference/sql/copy-into-table),
[transactions](https://docs.snowflake.com/en/sql-reference/transactions).

Because JSON is loaded as text, an invalid JSON line never fails a file; it is quarantined by
CDC. A file fails only when it cannot be read at all (for example a corrupt gzip). Backfills:
`snowflake/operations/backfill_date_range.sql`.

### Snowpipe (optional, usage)

A pipe cannot use `ON_ERROR = ABORT_STATEMENT`, `FILES` or `FORCE`
([CREATE PIPE](https://docs.snowflake.com/en/sql-reference/sql/create-pipe)), so
`RAW.PIPE_PRODUCT_USAGE` keeps the Snowpipe default `SKIP_FILE`, and the stream caveat above
applies to it. The failure mode is not documented, so it is detected:
`snowflake/operations/pipe_status.sql` lists pipe files whose `COPY_HISTORY` status is not
`LOADED` or whose `ROW_COUNT` differs from `ROW_PARSED`. If that ever returns rows, the fallback
is a stream-free landing table for the pipe plus an `INSERT ... SELECT` into RAW (not built).

### CRM managed schema evolution

Table-level `ENABLE_SCHEMA_EVOLUTION` does not apply to COPY run by a task
([schema evolution](https://docs.snowflake.com/en/user-guide/data-load-schema-evolution)), and
`MATCH_BY_COLUMN_NAME` silently ignores file columns that are not in the table. So the load
procedure manages it:

1. `INFER_SCHEMA(LOCATION => '@RAW.LANDING_STAGE', FILE_FORMAT => 'RAW.FF_CRM_CSV', FILES => (...),
   IGNORE_CASE => TRUE)` per selected file (the file format has `PARSE_HEADER = TRUE`). An
   unreadable header, or a column name outside `[A-Z][A-Z0-9_]*`, marks that file `LOAD_FAILED`.
2. Every header column missing from `RAW.CRM_ACCOUNTS` is added as `VARCHAR` with
   `ALTER TABLE ... ADD COLUMN IF NOT EXISTS` and logged in `OPS.SCHEMA_EVOLUTION_LOG`
   (`TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, SOURCE_FILE, LOAD_BATCH_ID, DETECTED_AT`).
3. Post-condition: every header column exists, otherwise the batch fails before any COPY.
4. COPY with `MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE` and `INCLUDE_METADATA`.

A column the source stops sending (or renames) still loads as NULL without an error; that
direction is caught by `snowflake/monitoring/crm_schema_drift.sql` (columns populated in the
previous batch and all NULL in the latest one, plus unlogged columns). The dbt staging model
selects explicit columns, so each logged column needs a decision there.
[INFER_SCHEMA](https://docs.snowflake.com/en/sql-reference/functions/infer_schema),
[ALTER TABLE](https://docs.snowflake.com/en/sql-reference/sql/alter-table).

## CDC (spec 3.2 rules 1-6)

One explicit transaction per call:

| Step | Statement |
|------|-----------|
| serialise | `UPDATE OPS.CDC_LOCK_<SOURCE>` (single-row table per source, first statement) |
| rule 1 | the only read of the stream: one `INSERT` into the transient buffer that also decides every row's outcome (`CDC_OUTCOME` = `INSERT`, `DUPLICATE`, `QUARANTINE`) |
| rule 2 | `TRY_PARSE_JSON(RAW_LINE)` NULL -> `INVALID_JSON` |
| rule 3 | contract gate, every failed rule listed in `ERROR_DETAIL` -> `CONTRACT_VIOLATION` |
| retraction | `EVENT_ID` in `OPS.EVENT_RETRACTIONS` for the source -> `RETRACTED` |
| rule 4 | `ROW_NUMBER()` per `EVENT_ID` by `(_INGESTED_AT, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)` |
| rule 5 | kept copy = CLEAN row if the `EVENT_ID` is in CLEAN, else the first copy of the batch; another hash -> `PAYLOAD_CONFLICT`, same hash -> duplicate; insert-only `MERGE` of first copies of unseen events |
| quarantine | `INSERT ... WHERE NOT EXISTS` on `QUARANTINE_ID` = `SHA2(_LOAD_BATCH_ID\|_SOURCE_FILE\|_SOURCE_FILE_ROW_NUMBER\|ERROR_CODE)` |
| rule 6 | counts per outcome; raise unless `ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED` and the `MERGE` inserted exactly the planned rows; `OPS.CDC_RUNS` row, buffer cleanup, `COMMIT` |

On error the procedure rolls back (CLEAN, QUARANTINE, audit and the stream offset together),
writes a `FAILED` `CDC_RUNS` row with `ERROR_MESSAGE` outside the transaction and re-raises.

The contract gate implements the spec 3.2 table and mirrors `src/srp/local/contract.py` rule
for rule: envelope (`event_id`, `entity_id` non-empty strings, one of 15 `event_type` values
with the matching `entity_type`, strict UTC timestamps, `entity_version` >= 1, `schema_version`
1..2, `supersedes_event_id` key present with `null` or string, `data.object` an object) and the
per-entity rules (enums, integer ranges, `items` / `lines` arrays checked element by element
with `FLATTEN`, equal billing intervals, discount and period ordering). The predicates in V007
use `TYPEOF` and `AS_VARCHAR` / `AS_INTEGER`, which return NULL for another type instead of
raising ([AS_INTEGER](https://docs.snowflake.com/en/sql-reference/functions/as_integer)), so a
malformed value can never fail the batch with a cast error. Integer means a JSON integer literal
(`TYPEOF = 'INTEGER'`), so `4900.0` is rejected; that `PARSE_JSON` keeps an integral decimal
literal as `DECIMAL` is assumed, not verified. `ERROR_DETAIL` wording differs from local.

## Quarantine operations

- **Replay** (`OPS.SP_REPLAY_QUARANTINE(source, dry_run)`, script
  `snowflake/operations/replay_quarantine.sql`): an operator inserts a full corrected line per
  record into `OPS.QUARANTINE_CORRECTIONS` (or the original line, after a gate fix). The
  procedure, under the CDC lock and in one transaction, appends each to RAW with
  `_LOAD_BATCH_ID = 'replay-<uuid>'`, the original `_SOURCE_FILE` / `_SOURCE_FILE_ROW_NUMBER`
  and `_REPLAY_OF_QUARANTINE_ID`, marks the record `RESOLUTION = 'REPLAYED'` and the correction
  applied. Only unresolved records are replayed; two corrections for one record or one source
  row raise. CDC then processes the replayed rows like any delivery.
- **Dismiss** (`snowflake/operations/resolve_quarantine.sql`): `RESOLUTION = 'DISMISSED'`.
- **Retract** (`OPS.SP_RETRACT_EVENT(event_id, source, reason)`, script
  `snowflake/operations/retract_event.sql`): for a CLEAN row that passed the gate but is wrong.
  Under the CDC lock, in one transaction: copy the row to quarantine as `RETRACTED` (resolved
  `DISMISSED`), insert `OPS.EVENT_RETRACTIONS (EVENT_ID, SOURCE, OCCURRED_AT, RETRACTED_AT,
  REASON, RETRACTED_BY)`, delete the CLEAN row. Idempotent per event. `SOURCE` values are
  `billing_events` / `product_usage_events`, which the dbt incremental models filter on.

## Delivery guarantees

- **At-least-once delivery into RAW.** A file can be loaded more than once: re-delivered under
  a new name, reloaded with `FORCE` or `LOAD_UNCERTAIN_FILES` (load metadata expires after 64
  days), loaded by both Snowpipe and a bulk backfill (their metadata is independent), or
  replayed from quarantine. RAW therefore holds duplicates by design.
- **Idempotent effect in CLEAN.** CLEAN is keyed by `EVENT_ID`; the `MERGE` only inserts and
  keeps the first copy. Re-processing any RAW row again (retry, stale stream recovery with
  `SHOW_INITIAL_ROWS`) changes nothing in CLEAN, and quarantine inserts are idempotent on
  `QUARANTINE_ID`. The only removal from CLEAN is `OPS.SP_RETRACT_EVENT`.
- **Atomic offset advance.** The stream offset moves only when the CDC transaction commits,
  together with CLEAN, QUARANTINE and `CDC_RUNS`. A failure leaves all of them unchanged.
- **Not guaranteed.** There is no end-to-end exactly-once claim. Loading and CDC are separate
  transactions, so RAW can be ahead of CLEAN for up to one schedule interval (or longer while
  a task is suspended). The first copy of an event wins, which is the first delivered, not
  necessarily the correct one; conflicting later copies wait in quarantine for a decision.
  Within a file, order is the file row number; across files only `(_INGESTED_AT, file name)`.
  Files deleted from the bucket before loading (90 day lifecycle) are lost.

## Watermark race and serialisation

dbt reads CLEAN incrementally by `_CDC_PROCESSED_AT`. Without serialisation, batch A could
take timestamp T1, batch B T2 > T1, B commit first, dbt record T2 as its watermark, and A then
commit rows stamped T1 < T2 that dbt never reads. Each source therefore has a single-row lock
table (`OPS.CDC_LOCK_BILLING_EVENTS`, `OPS.CDC_LOCK_PRODUCT_USAGE_EVENTS`) that CDC, replay and
retraction update first. On standard tables `UPDATE` takes a table-level lock, not a row lock
(row-level locking exists only for hybrid tables), which is why there is one table per source:
billing and usage never block each other. B waits until A commits and takes its timestamp only
after acquiring the lock, so commit order equals timestamp order per source. The wait is bounded
by `LOCK_TIMEOUT` (default 43200 s; an owner's rights procedure cannot change session
parameters) and in practice by the 30 minute task timeout. Residual assumption:
`CURRENT_TIMESTAMP()` is monotonic across Snowflake's service nodes; a short dbt lookback window
covers clock skew. [Resource locking](https://docs.snowflake.com/en/sql-reference/transactions#resource-locking).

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
- `INFER_SCHEMA` inside an owner's rights procedure (not listed among the restrictions, not
  run), and that COPY data errors (corrupt gzip, unreadable file) carry SQLSTATE class 22,
  which the per-file fallback relies on; other errors fail the batch instead.
- Adding a column to a RAW table keeps the offsets of the streams on it (the table is not
  recreated).
- What `ON_ERROR = SKIP_FILE` actually does in the pipe with the stream on the target; it is
  monitored instead (see Snowpipe above).
