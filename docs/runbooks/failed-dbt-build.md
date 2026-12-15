# Runbook: failed dbt build

**Detection:** dbt exits non-zero; `OPS.DBT_RUN_RESULTS` has nodes with `STATUS` `error` or
`fail` (`snowflake/monitoring/failed_batches.sql`, last result); the dbt CI job fails.

**Impact:** marts keep the state of the last successful build (tables are replaced only when a
model succeeds); freshness of the marts degrades.

## Diagnose

1. Failed nodes and messages in `OPS.DBT_RUN_RESULTS` for the invocation.
2. By type:
   - model compile or SQL error: a code change; reproduce locally on DuckDB (docs/local-development.md);
   - test failure (`fail`): a data problem; check quarantine and reconciliation
     ([reconciliation-failure](reconciliation-failure.md));
   - `insufficient privileges`: a grant or future grant is missing; run
     `snowflake/tests/infrastructure_validation.sql` and `permission_tests.sql`;
   - warehouse suspended: [credit-quota-reached](credit-quota-reached.md);
   - the insert into `OPS.DBT_RUN_RESULTS` itself failed: the table or its grant to
     `ANALYTICS_RW` is missing (deployment V005).
3. Upstream: are CLEAN tables fresh (`freshness_by_source.sql`)?

## Fix

Fix the code or the data cause, then rerun only what failed:
`dbt build --select result:error+ result:fail+ --state <previous target>` or the affected models.
Incremental models with a wrong state: `dbt build --select <model> --full-refresh`.

## Verify

The invocation in `OPS.DBT_RUN_RESULTS` has no failed nodes; mart freshness restored. On an
Enterprise account, `snowflake/security/03_verify_policy_attachments.sql` confirms the post-hook
re-attached the policies after rebuilds.
