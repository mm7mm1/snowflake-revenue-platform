# Runbook: failed deployment and rollback

**Detection:** `scripts/deploy_snowflake_sql.sh` stops with "error: <file> failed"; the
deploy-snowflake workflow fails; `infrastructure_validation.sql` or `permission_tests.sql`
raise after the deploy.

**State after a failure:** files before the failing one are applied and recorded in
`OPS.SCHEMA_MIGRATIONS` with the deploy id; the failing file may be partially applied (DDL
commits per statement); later files are not applied. Task roots may be suspended (V013 suspends
them before replacing).

## Diagnose

1. The last 40 lines of the Snowflake CLI output printed by the script.
2. Common causes: missing privilege (role, integration usage), a template variable not passed
   (`gcs_bucket`, `pubsub_subscription`), an object in a state that blocks replacement (a task
   root still running), an incompatible change to an existing object.
3. What was applied: `SELECT * FROM OPS.SCHEMA_MIGRATIONS ORDER BY APPLIED_AT DESC;`

## Fix forward (preferred)

All files are idempotent: fix the cause and rerun the whole deployment
`scripts/deploy_snowflake_sql.sh <ENV> --gcs-bucket <bucket>`.

## Roll back

1. `snow sql -f snowflake/operations/suspend_tasks.sql -D env=<ENV>`.
2. Code objects (procedures, functions, tasks): check out the previous release and redeploy it;
   `CREATE OR REPLACE` restores the old definitions.
3. Data or table changes made by the release (within 1 day on Standard edition):
   - a replaced table: rename the new one and `UNDROP` the old one;
   - changed rows: clone the table `BEFORE (STATEMENT => <query id>)` or `AT (TIMESTAMP => <pre-deploy>)`,
     validate counts and `HASH_AGG`, then `ALTER TABLE ... SWAP WITH ...`;
   - streams on swapped or restored RAW tables must be recreated
     ([stale-stream](stale-stream.md) procedure).
   Rehearse with `snowflake/recovery/` ([recovery](../recovery.md)).
4. Validate: `infrastructure_validation.sql`, `permission_tests.sql`, then `resume_tasks.sql`.

## Verify

Deployment rerun succeeds end to end; both test files pass; the next task graph run succeeds.
