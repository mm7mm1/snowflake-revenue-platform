# Runbook: credit quota reached

**Detection:** resource monitor notification at 75 % / 90 %; at 100 % `SRP_<ENV>_RM` suspends
the three warehouses (running queries finish), at 110 % immediately (running queries are
cancelled). Tasks and dbt then fail with warehouse-suspended errors.
Queries: `snowflake/monitoring/warehouse_metering.sql`, `cost_by_query_tag.sql`.

**Impact:** all processing stops until the monthly reset or a quota change. Snowpipe keeps
loading (serverless, not covered by the monitor) and keeps costing credits.

## Diagnose

1. Month to date and projection: `warehouse_metering.sql`.
2. Who spent it: `cost_by_query_tag.sql` (tasks, dbt, operations, untagged ad hoc work) and
   per warehouse. A high idle share means many short resumes (per-resume minimum).
3. Typical causes: schedules left resumed outside test windows, the usage CDC triggering every
   900 s, an expensive ad hoc query, a forgotten benchmark warehouse
   (`resource_monitor_coverage.sql`).

## Fix

1. Stop the source of spend: `snowflake/operations/suspend_tasks.sql`; pause Snowpipe if needed
   (`ALTER PIPE RAW.PIPE_PRODUCT_USAGE SET PIPE_EXECUTION_PAUSED = TRUE`); drop benchmark
   warehouses (`snowflake/performance/99_teardown.sql`).
2. Either wait for the monthly reset, or have the owner of the budget approve a temporary quota
   increase, applied by an administrator (`ACCOUNTADMIN`) through Terraform
   `monthly_credit_quota`. Do not create an unmonitored warehouse to work around the monitor.
3. Reduce recurring cost: shorter test windows, a larger usage trigger interval
   (docs/cost-management.md).

## Verify

Warehouses resume after the reset or increase; projected month credits below the quota;
resume tasks only for the next planned window.
