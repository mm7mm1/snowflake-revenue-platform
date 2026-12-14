# Runbook: task suspended

**Detection:** `SHOW TASKS` shows a root `suspended` although the environment should run;
`OPS.TASK_GRAPH_RUNS` has no new rows; freshness SLO missed.
Query: `snowflake/operations/task_failures.sql`.

**Causes:**

1. `SUSPEND_TASK_AFTER_NUM_FAILURES = 3`: three consecutive failed runs (after automatic
   retries) suspend the root.
2. The resource monitor suspended `SRP_<ENV>_INGEST_WH`: task runs fail until the quota resets
   ([credit-quota-reached](credit-quota-reached.md)).
3. Deliberate: a deployment (V013 suspends roots before replacing them), `suspend_tasks.sql`,
   or a cost window ended.

## Diagnose

1. `task_failures.sql`: failed runs with `ERROR_MESSAGE` for the last 7 days.
2. Follow the error: load errors -> [failed-load](failed-load.md); CDC errors (`CDC_RUNS`
   `FAILED` with `ERROR_MESSAGE`) -> fix the cause; stale stream ->
   [stale-stream](stale-stream.md).

## Fix

1. Fix the cause, then run the work once by hand to prove it:
   `EXECUTE TASK OPS.T_INGEST_BILLING_ROOT;` as `SRP_<ENV>_INGEST` (runs the whole graph).
2. Resume: `snow sql -f snowflake/operations/resume_tasks.sql -D env=DEV` (children and the
   finalizer before the root).

Missed hourly runs need no backfill: the next billing load picks up every file not yet loaded.

## Verify

A new `TASK_GRAPH_RUNS` row with `STATUS = SUCCEEDED`; `SHOW TASKS` shows `started`.
