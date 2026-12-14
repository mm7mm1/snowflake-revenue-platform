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
| bad rows written to CLEAN or a mart (wrong DML) | `CLONE ... BEFORE (STATEMENT => id)`, validate, `SWAP WITH` | rebuild from RAW (CDC is idempotent) |
| table dropped or replaced by `CREATE OR REPLACE` | `UNDROP` (rename the replacing table first) | rebuild from RAW / dbt |
| failed deployment of code objects | redeploy the previous revision | - |
| failed deployment that changed data | swap back to the kept old version | clone the database `AT` the pre-deploy timestamp |
| stale stream | `snowflake/operations/stream_recovery.sql` | - |
| RAW damaged | Time Travel within 1 day | reload from the bucket (90 day lifecycle, versioning on) |

RAW is the system of record inside Snowflake: CLEAN and QUARANTINE can always be rebuilt from it
by recreating the stream with `SHOW_INITIAL_ROWS` and running CDC, and the dbt layers from CLEAN.
The bucket is the system of record for RAW within its 90 day lifecycle.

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
- Clone first, validate (counts plus `HASH_AGG`), then cut over: never restore in place.
- Suspend tasks (`suspend_tasks.sql`) before touching tables the tasks write.
