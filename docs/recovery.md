# Recovery

Recovery options for the Snowflake environments and a disposable lab to rehearse them. The lab
scripts have not been run against an account; everything below describes intended behaviour.

## Edition limits

The project targets Standard edition: `DATA_RETENTION_TIME_IN_DAYS = 1` (the Standard maximum),
so Time Travel, `UNDROP` and clones `AT` a past point work only within 24 hours. Permanent
objects then spend 7 days in Fail-safe, which only Snowflake Support can recover from; it is
not a self-service recovery path. Transient tables (the CDC buffers) have no Fail-safe.
`BEFORE (STATEMENT => id)` additionally needs a query from the last 14 days.

## What protects what

| Failure | First choice | Fallback |
|---------|--------------|----------|
| bad rows written to CLEAN by wrong DML (within 1 day) | `CLONE ... BEFORE (STATEMENT => id)`, validate, restore in place (below) | truncate and reprocess from RAW (below) |
| individual wrong events in CLEAN that passed the gate | `OPS.SP_RETRACT_EVENT` per event (`retract_event.sql`) | - |
| bad rows in a mart | dbt rebuild of the model (`--full-refresh` for incrementals) | clone `BEFORE (STATEMENT)` |
| table dropped or replaced by `CREATE OR REPLACE` | `UNDROP` (rename the replacing table first) | rebuild from RAW / dbt |
| failed deployment of code objects | redeploy the previous revision | - |
| failed deployment that changed data | swap back to the kept old version | clone the database `AT` the pre-deploy timestamp |
| stale stream | `snowflake/operations/stream_recovery.sql` | - |
| RAW damaged | Time Travel within 1 day | reload from the bucket (90 day lifecycle, versioning on) |

RAW is the system of record inside Snowflake and the bucket is the system of record for RAW
within its 90 day lifecycle. Rebuilding CLEAN from RAW is not automatic, though: the CDC `MERGE`
is insert-only, so re-processing RAW never repairs or removes a row that is already in CLEAN
(that is what makes it idempotent). A wrong CLEAN row stays until it is retracted or CLEAN is
emptied first.

### Truncate and reprocess CLEAN (one source)

For damage that is too broad for retractions. Run as `SRP_<ENV>_OWNER` (the ingestion role has
no DML), with the tasks suspended (`suspend_tasks.sql`):

1. Keep a copy: `CREATE TABLE CLEAN.BILLING_EVENTS_BAD CLONE CLEAN.BILLING_EVENTS;` (and the
   quarantine table).
2. `TRUNCATE TABLE CLEAN.BILLING_EVENTS;` and, unless resolutions must be kept, the matching
   quarantine table. Keep `OPS.EVENT_RETRACTIONS`: retracted events stay retracted.
3. Recreate the stream with `SHOW_INITIAL_ROWS = TRUE` (`stream_recovery.sql`) and run the CDC
   procedure. Every RAW row is classified again; `_CDC_PROCESSED_AT` is new for all rows.
4. Validate counts against RAW (`snowflake/monitoring/reconciliation_raw_clean.sql`), then run
   dbt with `--full-refresh` for the incremental models. The reprocessed rows all get a new
   `_CDC_PROCESSED_AT`, so an incremental run would read them again but would not remove what
   the bad rows left in the models; a full refresh rebuilds them.
5. Resume the tasks; drop the `_BAD` copies after acceptance.

`TRUNCATE` keeps the table object, its grants, its change tracking and the dynamic table's
dependency, so `MARTS.MART_DUNNING_QUEUE` keeps refreshing incrementally (it processes the
deletes and re-inserts as changes).

### Restore by clone and SWAP: consequences

`ALTER TABLE CLEAN.BILLING_EVENTS SWAP WITH <restored clone>` replaces the table object under
the name. Consequences for this platform:

- The swapped-in clone has its own change tracking state. `CREATE OR REPLACE` of a dynamic
  table's base table forces the dynamic table to reinitialize; a swap is treated the same way
  here (likely reinitialization, a full refresh on the `TRANSFORM` warehouse; not verified).
  Re-run V014 (`ALTER TABLE ... SET CHANGE_TRACKING = TRUE`) on the new object.
  [Dynamic table changes](https://docs.snowflake.com/en/user-guide/dynamic-tables/modify).
- Grants: create the clone with `COPY GRANTS`, otherwise the readers lose access.
- Streams on a swapped RAW table follow the object; recreate them (`stream_recovery.sql`).
- dbt incremental models do not see the restored rows unless their `_CDC_PROCESSED_AT` is newer
  than the watermark; run `--full-refresh` afterwards.

Because of the dynamic table and the stream, an in-place restore (`TRUNCATE` + `INSERT ...
SELECT` from the validated clone, in one transaction) is preferred for CLEAN; `SWAP WITH` stays
the tool for marts and for the lab.

## Recovery lab (`snowflake/recovery/`)

Each step takes `-D env=DEV -D lab_id=<UTC timestamp, e.g. 20261214T120000Z>` and works only on
`SRP_<ENV>_RECOVERY_LAB_<lab_id>` (and its `_PIT` copy); the environment database is only read.
Steps run as `SYSADMIN`, which has `CREATE DATABASE` and inherits `SRP_<ENV>_OWNER`.

| Step | What it shows |
|------|---------------|
| `01_create_lab.sql` | zero-copy clone `AT` a timestamp, `IGNORE TABLES WITH INSUFFICIENT DATA RETENTION`; cloned tasks suspended and the cloned pipe paused (it would share the bucket); `LAB_META` schema with a compare procedure |
| `02_validate_clone.sql` | row count and `HASH_AGG(*)` per table, lab versus source `AT` the clone point |
| `03_time_travel.sql` | accidental `DELETE`, `AT (OFFSET)` and `BEFORE (STATEMENT)` reads, restore by clone + `SWAP WITH`, validation against the pre-incident hash |
| `04_drop_undrop.sql` | `DROP`/`UNDROP` of a table and a schema; recovery after `CREATE OR REPLACE` by rename + `UNDROP` |
| `05_swap_cutover_and_rollback.sql` | blue/green cutover with `SWAP WITH`; rollback by swapping back, by `UNDROP` of a dropped old version, and by a point-in-time database clone |
| `99_teardown.sql` | retention 0, then `DROP DATABASE` of the lab databases |

Validation results are stored in `LAB_META.VALIDATION_RESULTS` and printed by the teardown.

## Rules learned from the lab design

- `SWAP WITH` exchanges names, not history: after a swap, Time Travel on the live name reads
  the new object. Keep the old version (it now has the other name) until the release is
  accepted, and roll back with it.
- Streams follow the table object. After swapping, replacing or restoring a RAW table, recreate
  its stream (`stream_recovery.sql`); the CDC is idempotent, so `SHOW_INITIAL_ROWS` is safe.
- `CREATE OR REPLACE` drops grants unless `COPY GRANTS` is used; clones used for restores use
  `COPY GRANTS`. dbt rebuilds also drop policy attachments; the dbt post-hook re-applies them.
- Clone first, validate (counts plus `HASH_AGG`), then cut over. For CLEAN, cut over in place
  (`TRUNCATE` + `INSERT ... SELECT` from the validated clone) to keep change tracking and the
  dynamic table's dependency; for other tables `SWAP WITH`.
- Suspend tasks (`suspend_tasks.sql`) before touching tables the tasks write.
