# Service level objectives

Objectives for the Snowflake data plane while schedules are resumed. DEV runs in test windows
(cost, see [cost-management.md](cost-management.md)), so the objectives are evaluated only over
periods in which the tasks were resumed. Targets are initial proposals, not yet calibrated
against measurements.

| SLI | Definition | Target | Query |
|-----|-----------|--------|-------|
| Freshness, billing | minutes since the newest `CLEAN.BILLING_EVENTS._INGESTED_AT` | <= 150 min for 95 % of hourly checks | `monitoring/freshness_by_source.sql` |
| Freshness, usage | minutes since the newest `CLEAN.PRODUCT_USAGE_EVENTS._INGESTED_AT` while files arrive | <= 45 min for 95 % of checks | same |
| Freshness, CRM and FX | minutes since the last successful load batch | <= 26 h (daily load at 06:30 UTC) | same |
| Completeness, files | landed files neither loaded nor recorded as failed after 2 h | 0 | `monitoring/files_landed_vs_loaded.sql` |
| Completeness, CDC | `ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED` per `CDC_RUNS` row, each count taken from its own classification, and `MERGE` row count = planned inserts | always: the CDC procedure raises and rolls back otherwise, so a violation shows as a `FAILED` run, not as a bad row | `OPS.CDC_RUNS` (`STATUS = 'FAILED'`, error `-20131`/`-20132`) |
| Correctness, reconciliation | parseable RAW event ids neither in CLEAN, nor quarantined, nor pending in the stream | 0 | `monitoring/reconciliation_raw_clean.sql` |
| Correctness, quarantine rate | quarantined / read per source and day | < 1 %, and no spike (3 x trailing 7-day average) | `monitoring/quarantine_growth.sql` |
| Correctness, conflicts | unresolved `PAYLOAD_CONFLICT` rows older than 2 days | 0 | same |
| Correctness, business | dbt reconciliation and data quality tests | all pass | `OPS.DBT_RUN_RESULTS`, dbt `MONITORING` models |
| Success rate, pipeline | task graph runs with `STATUS = SUCCEEDED` / all runs, 30 days | >= 99 % | `OPS.TASK_GRAPH_RUNS` |
| Success rate, CDC | `CDC_RUNS` succeeded / all, 30 days | >= 99 % | `monitoring/failed_batches.sql` |
| Success rate, dbt | invocations without failed nodes / all, 30 days | >= 95 % | `OPS.DBT_RUN_RESULTS` |

Why these numbers:

- Billing: hourly schedule (60 min) + up to two automatic retries + run time + one missed
  schedule tolerated = 150 min.
- Usage: Snowpipe latency (minutes) + the 900 s minimum trigger interval + run time, with
  margin. Raising the trigger interval for cost raises this target accordingly.
- Reference data is daily by contract (spec 2.3, 2.4).

## Error budget policy

When a 30-day objective is missed, new feature work on the affected pipeline stops until the
cause has a fix or an accepted runbook change. Planned suspensions (cost windows, maintenance)
are excluded from the window; unplanned suspensions by `SUSPEND_TASK_AFTER_NUM_FAILURES` or the
resource monitor count as failures.

## Alert to runbook map

| Signal | Runbook |
|--------|---------|
| batch `FAILED` / `PARTIAL`, files `LOAD_FAILED` | [failed-load](runbooks/failed-load.md), [corrupt-file](runbooks/corrupt-file.md) |
| quarantine spike | [quarantine-spike](runbooks/quarantine-spike.md) |
| stream stale or close to stale | [stale-stream](runbooks/stale-stream.md) |
| task root suspended | [task-suspended](runbooks/task-suspended.md) |
| dbt node failed | [failed-dbt-build](runbooks/failed-dbt-build.md) |
| reconciliation mismatch | [reconciliation-failure](runbooks/reconciliation-failure.md) |
| deployment failed | [failed-deployment](runbooks/failed-deployment.md) |
| resource monitor at 90 % or suspended | [credit-quota-reached](runbooks/credit-quota-reached.md) |
