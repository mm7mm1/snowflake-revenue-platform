# Performance experiments

Planned Snowflake experiments with a deterministic synthetic dataset. **No experiment has been
run; every result below is "not yet measured".** Scripts: `snowflake/performance/`.

## Cost guard rails

- Approval first: `00_guardrails.sql` needs `-D approval=<reference>`; without it the template
  does not render. An administrator assigns both benchmark warehouses to `SRP_<ENV>_RM`.
- Two warehouses only: `SRP_<ENV>_BENCH_XS_WH` (default for everything) and
  `SRP_<ENV>_BENCH_S_WH` (spilling comparison only, suspended right after use). Both: created
  suspended, auto-suspend 60 s, statement timeout 600 s, queue timeout 300 s.
- Dataset size is a parameter (`bench_customers`, `bench_days`, `bench_usage_rows`, default
  20 million usage rows). Expected spend for a full run at the defaults: below one credit
  (estimate).
- No clustering key is created; `08_clustering.sql` only reads clustering information.
- `99_teardown.sql` drops the `BENCH` schema and both warehouses; results stay in
  `OPS.PERF_BENCHMARK_RESULTS`.

## Running

```bash
snow sql -f snowflake/performance/00_guardrails.sql -D env=DEV -D approval=<reference>
snow sql -f snowflake/performance/01_bench_dataset.sql -D env=DEV -D seed=42 \
  -D bench_customers=30000 -D bench_days=730 -D bench_usage_rows=20000000
for f in 02_pruning 03_join_efficiency 04_spilling 05_result_cache 06_warehouse_cache \
         07_full_vs_incremental 08_clustering; do
  snow sql -f snowflake/performance/$f.sql -D env=DEV -D run_id=bench001 -D seed=42 -D bench_customers=30000
done
snow sql -f snowflake/performance/09_capture_results.sql -D env=DEV -D run_id=bench001
snow sql -f snowflake/performance/99_teardown.sql -D env=DEV
```

Each measured query carries the tag `srp:<env>:perf:<run_id>:<experiment>:<variant>`;
`09_capture_results.sql` reads them from `INFORMATION_SCHEMA.QUERY_HISTORY_BY_USER` and adds
`GET_QUERY_OPERATOR_STATS` per query. The dataset fingerprint (`HASH_AGG`) printed by
`01_bench_dataset.sql` identifies the data a run used.

## Experiments

| Experiment | Hypothesis | Metric | Result |
|-----------|-----------|--------|--------|
| pruning: date-ordered vs shuffled table, one-week filter | ordered load prunes most partitions; shuffled scans nearly all | partitions scanned / total | not yet measured |
| pruning: `TO_VARCHAR(date)` predicate | prunes worse than a plain range predicate | partitions scanned / total | not yet measured |
| join: join-then-aggregate vs aggregate-then-join | similar, optimizer pushes aggregation | execution ms, operator rows | not yet measured |
| join: non-unique key fan-out | join output rows far above input rows | join operator output rows | not yet measured |
| spilling: window over the full table, XSMALL vs SMALL | XSMALL spills locally; SMALL cheaper only if > 2x faster | bytes spilled, execution ms, credits | not yet measured |
| result cache on / off | second identical run served from cache, zero bytes scanned | bytes scanned, elapsed ms | not yet measured |
| warehouse cache cold / warm | warm run reads mostly from local cache | percentage scanned from cache | not yet measured |
| full rebuild vs incremental merge (3-day lookback) | incremental much faster once history is large | elapsed ms; dbt model timings from `OPS.DBT_RUN_RESULTS` | not yet measured |
| clustering depth | date-ordered table close to depth 1; clustering key not justified | `SYSTEM$CLUSTERING_INFORMATION` average depth | not yet measured |

## Decisions that wait for results

- Warehouse size for dbt (stays XSMALL unless spilling dominates the build).
- Whether any table needs a clustering key (needs measured pruning gain and an estimate of
  reclustering credits, which the resource monitor does not cap).
- `USER_TASK_MINIMUM_TRIGGER_INTERVAL_IN_SECONDS` for usage CDC (freshness versus per-resume
  minimum billing).
