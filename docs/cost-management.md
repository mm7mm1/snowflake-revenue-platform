# Cost management

Monthly credit estimates for DEV and TEST, the controls that cap them, and the queries that
show actual spend. All figures are estimates derived from the assumptions below; none has been
measured. Replace them with `snowflake/monitoring/warehouse_metering.sql` output after a month.

## Pricing inputs

| Input | Value | Note |
|-------|-------|------|
| price per credit `P` | variable | depends on edition, cloud, region and contract; the monitoring queries take `-D credit_price_usd=<P>` (3.00 is only a sample value) |
| XSMALL warehouse | 1 credit per hour | per-second billing, 60 s minimum per resume |
| SMALL warehouse | 2 credits per hour | benchmarks only |
| auto-suspend | 60 s | every resume therefore costs at least about 2 minutes of credits when the work takes under a minute |
| Snowpipe | credits per GB loaded | 0.0037 credits per GB (uncompressed size for JSON/CSV) at the rate published with the per-GB model (December 2025); check the current Service Consumption Table |
| cloud services | free up to 10 % of daily warehouse compute | DDL, metadata, `WHEN` condition checks of triggered tasks |
| storage | per TB-month | datasets here are a few GB: negligible |

## Assumptions per run (XSMALL)

| Workload | Active time per run | Credits per run |
|----------|--------------------|-----------------|
| billing graph (COPY, CDC, finalizer on one resume) | ~40 s + 60 s idle tail | ~0.028 |
| usage CDC (triggered) | ~15 s + 60 s tail | ~0.021 |
| daily reference load (CRM, FX) | ~30 s + 60 s tail | ~0.025 |
| dbt build | ~6 min | ~0.10 |
| dynamic table refresh `MART_DUNNING_QUEUE`, scheduled (production `target_lag` 1 hour) | ~10 s + 60 s tail when CLEAN or FX changed | ~0.02 |
| CI deployment: migrations, infrastructure and permission tests | ~3 min of warehouse time | ~0.05 |

## Monthly estimates

| Scenario | Billing | Usage CDC | Reference | dbt | Other | Total |
|----------|---------|-----------|-----------|-----|-------|-------|
| DEV, tasks resumed 24/7 | 720 runs = 20 | up to 2880 runs = 60 | 0.8 | 30 builds = 3 | ad hoc 5 | **~89** |
| DEV, test windows (8 x 8 h per month) | 64 runs = 1.8 | 256 runs = 5.4 | 0.8 | 20 builds = 2 | ad hoc 5 | **~15** |
| TEST, CI only (40 pipeline runs: deploy, tests, dbt build) | - | - | - | 40 x 0.10 = 4 | 40 x 0.05 = 2 | **~6** |

Cost in currency = credits x `P`. Conclusions:

- Running the schedules continuously would exceed the DEV quota (20 credits) in about a week;
  the resource monitor would suspend the warehouses at 100 %. Tasks are therefore created
  suspended and resumed only for test windows (`snowflake/operations/resume_tasks.sql`, then
  `suspend_tasks.sql`).
- The usage CDC task dominates when data flows continuously: each run pays the 60 s minimum.
  `USER_TASK_MINIMUM_TRIGGER_INTERVAL_IN_SECONDS = 900` bounds it to 96 runs per day; raise it
  if freshness allows (docs/slo.md).
- TEST (quota 10) supports roughly 60 CI pipeline runs per month at these assumptions.

## Dynamic table refresh

`MARTS.MART_DUNNING_QUEUE` is the only dynamic table. Its refreshes run on the warehouse set in
its definition (the transform warehouse by default), so they are capped by the resource monitor,
and they are billed like any query on that warehouse, including the 60 s minimum when the
refresh resumes it. If neither `CLEAN.BILLING_EVENTS` nor `RAW.FX_RATES` changed since the last
refresh, Snowflake skips it without resuming the warehouse (cloud services only). Change
tracking on the two base tables (V014) adds a little storage per changed row.
[Dynamic table cost](https://docs.snowflake.com/en/user-guide/dynamic-tables-cost),
[target lag](https://docs.snowflake.com/en/user-guide/dynamic-tables-target-lag).

| Setting (`dunning_queue_target_lag`) | When it refreshes | Monthly credits (XSMALL) |
|---|---|---|
| unset (default; DEV, TEST, CI) | scheduler disabled; only the `ALTER DYNAMIC TABLE ... REFRESH` that dbt issues on each run | inside the dbt build estimate (a few seconds per run) |
| `'1 hour'` (production) | at most hourly, but only when billing or FX data changed; billing loads hourly, so in practice up to 24 per day | up to ~24 x 0.02 x 30 = **~14** if each refresh resumes the warehouse alone; less when it overlaps other work on the same warehouse |
| `'downstream'` | never on its own: with no downstream dynamic table Snowflake does not refresh it, and dbt skips an unchanged dynamic table whose scheduler is enabled | 0, but the mart goes stale; not used |

The production figure is an upper bound from the per-run assumption, not a measurement. A
reinitialization (after `CREATE OR REPLACE` or a likely `SWAP WITH` of a base table, see
[recovery.md](recovery.md)) is a full refresh and costs more than an incremental one. Watch
actual refresh credits with `snowflake/monitoring/serverless_costs.sql` (dynamic table section)
and `warehouse_metering.sql`.

## Controls

- Resource monitor `SRP_<ENV>_RM` on the three warehouses (spec 3.4): notify 75 % and 90 %,
  suspend 100 %, suspend immediately 110 %. Benchmark warehouses are assigned to it too.
- XSMALL everywhere, 60 s auto-suspend, statement timeouts 1800 s / 600 s, single cluster.
- Tasks on a user-managed warehouse instead of serverless tasks, so the monitor caps them;
  `EXECUTE MANAGED TASK` is not granted.
- No clustering keys, no search optimization, no materialized views.

**Not covered by resource monitors:** Snowpipe, serverless tasks, automatic clustering,
storage, and cloud services that do not run on a warehouse. Watch them with
`snowflake/monitoring/serverless_costs.sql` and, where the account has it, a Snowflake budget
(notifications; it does not stop pipes by itself). To stop Snowpipe spend, pause the pipe:
`ALTER PIPE RAW.PIPE_PRODUCT_USAGE SET PIPE_EXECUTION_PAUSED = TRUE`.

## Monitoring queries (`snowflake/monitoring/`)

| File | Shows |
|------|-------|
| `warehouse_metering.sql` | credits per day and warehouse, month to date versus quota, projection |
| `cost_by_query_tag.sql` | attributed compute by query tag; idle time is not attributed (limitations in the file) |
| `serverless_costs.sql` | Snowpipe per GB, serverless tasks, clustering, credits by service type, dynamic table refreshes |
| `storage.sql` | active, Time Travel, Fail-safe and clone-retained bytes per table |
| `resource_monitor_coverage.sql` | warehouses without the monitor |

`ACCOUNT_USAGE` views lag up to 3 hours (query attribution up to 8 hours) and need the
`SNOWFLAKE.USAGE_VIEWER` database role, granted once by an administrator. Runbook for a reached
quota: [runbooks/credit-quota-reached.md](runbooks/credit-quota-reached.md).
