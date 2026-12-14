# ADR 0003: dbt Core for modelling, native SQL only below the CLEAN layer

Status: Accepted

## Context
Transformations from CLEAN to marts involve ~30 models, SCD2 logic, incremental facts and
financial tests. Options: dbt, Snowflake stored procedures + tasks, dynamic tables.

## Decision
dbt Core 1.12 with dbt-snowflake, and dbt-duckdb for the local path (ADR 0009).
- Lineage, documentation, contracts, generic and singular tests and unit tests come with the
  framework; tests run in the same `dbt build` DAG, so a failed upstream test stops
  downstream models.
- Incremental logic is explicit and reviewable (`fct_daily_subscription_snapshot` uses a
  change-driven reprocessing window, spec section 4.1).
- Native SQL (procedures, streams, tasks) is kept for ingestion and CDC, where transactions
  over streams and multi-table writes are required and dbt adds nothing.
- No dbt packages: the few cross-database macros needed are written in the project, which
  keeps CI offline-friendly and avoids version coupling.

dbt Core 1.12 is pinned rather than the newer dbt engine because the DuckDB adapter is
required for the credential-free path.

## Consequences
- Adapter differences are isolated in `dbt/macros/cross_db/` and exercised on DuckDB in CI;
  the Snowflake-specific branch is compiled but only executed against a real account.
- dbt tests run after a model is materialized, so a failing test on a mart does not prevent
  that mart from being replaced. Financial identities are therefore tested on intermediate
  models before marts are built, and rollback uses Time Travel (docs/recovery.md).
