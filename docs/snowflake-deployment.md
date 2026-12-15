# Snowflake SQL deployment

How the native SQL in `snowflake/` reaches an environment. Terraform ([terraform.md](terraform.md))
creates the database, schemas, warehouses, roles, grants, the resource monitor, the storage
integration and the service users; this layer creates everything inside the schemas. None of
the commands below has been run against an account in this repository.

## Prerequisites

| Need | Provided by |
|------|-------------|
| Snowflake CLI (`snow`) with a connection | operator or CI (`-x` with `SNOWFLAKE_*` variables) |
| `SRP_<ENV>_OWNER` for the deploying user | `ci_granted_roles = ["TRANSFORMER", "OWNER"]` for CI; engineers via `SYSADMIN` |
| `USAGE` on `SRP_<ENV>_GCS_INT` for `SRP_<ENV>_OWNER` | Terraform `gcs_landing` (`stage_owner_role_name`) |
| `EXECUTE TASK` and `USAGE` on `SRP_<ENV>_INGEST_WH` for `SRP_<ENV>_INGEST` | Terraform |
| landing bucket name | `--gcs-bucket` or `SRP_GCS_BUCKET` (Terraform output `landing_bucket_name`) |
| `SRP_PROVISIONER`, Pub/Sub subscription | only for the optional Snowpipe |

## Deploy

```bash
scripts/deploy_snowflake_sql.sh DEV --gcs-bucket <project>-srp-dev-landing [--connection dev] [--dry-run]
```

The script applies `snowflake/migrations/V*.sql` in name order with
`snow sql --enable-templating STANDARD -D env=<ENV> -D gcs_bucket=<bucket>`. After each file it
records the file name and SHA-256 in `OPS.SCHEMA_MIGRATIONS` in the same connection, so a file
that fails is never recorded. It stops at the first failure and points to
[runbooks/failed-deployment.md](runbooks/failed-deployment.md).

Every file is re-runnable, and the whole ordered set runs on every deployment:

- stateful objects (tables, streams, stage, file formats, pipe, integration) use
  `CREATE ... IF NOT EXISTS`; later changes are new files with `ALTER` (example: V014);
- code objects (functions, procedures, tasks) use `CREATE OR REPLACE`; V013 suspends the task
  roots first because a running root cannot be replaced;
- grants are repeated, which is harmless.

### Upgrading an environment with schema-wide procedure grants

Environments created before 2026-12-15 have `USAGE` on all and future OPS procedures granted to
`RAW_RW` by Terraform. Order matters, because removing the `ON ALL` grant also removes the
explicit `USAGE` grants of the migrations:

1. `suspend_tasks.sql` (the tasks cannot call their procedures between steps 2 and 3);
2. `terraform apply`: the plan destroys exactly two grants, `future_objects` and
   `existing_objects` for `RAW_RW|OPS|PROCEDURES`;
3. `scripts/deploy_snowflake_sql.sh <ENV> ...`: grants the five routine procedures again and
   revokes `SP_REPLAY_QUARANTINE` and `SP_RETRACT_EVENT`;
4. `infrastructure_validation.sql` (`procedure_grantees`, `no_future_procedure_grants`) and
   `permission_tests.sql`, then `resume_tasks.sql`.

A new environment needs nothing special: Terraform first, then the migrations, as always.
In the reverse order nothing is exposed, but the tasks fail until the migrations run again.

Never edit a released `CREATE TABLE`: an existing table would silently keep the old definition.

## After the deploy

1. `snow sql -f snowflake/tests/infrastructure_validation.sql -D env=<ENV>` as
   `SRP_<ENV>_OWNER`: warehouses, resource monitor assignment, quota and triggers (visible
   through the `MONITOR` grant from Terraform; not visible or not assigned = FAIL), managed
   access, future grants (including no write grants for `RAW_RW` and none on procedures), who may
   call each procedure, task ownership. Only the
   service user check is skipped, because `OWNER` cannot list user grants.
2. `snow sql -f snowflake/tests/permission_tests.sql -D env=<ENV>`: positive and negative
   tests per role; needs a user with `SRP_<ENV>_OWNER`.
3. `snow sql -f snowflake/tests/atomic_publication_test.sql -D env=<ENV>` as
   `SRP_<ENV>_TRANSFORMER`, before the first dbt build: the block that publishes the daily
   facts commits or rolls back as a whole.
4. Resume the schedules only when the environment should run:
   `snow sql -f snowflake/operations/resume_tasks.sql -D env=<ENV>` (cost:
   [cost-management.md](cost-management.md)). Stop with `suspend_tasks.sql`.

CI (`.github/workflows/deploy-snowflake.yml`) runs `bash scripts/deploy_snowflake_sql.sh TEST`
followed by steps 1 to 3; it must provide `SRP_GCS_BUCKET`.

dbt run variables. DEV and TEST use the defaults: `as_of_date` is derived from the latest
committed billing data (macro `get_as_of_date` in `dbt/macros/run_context.sql`) and
`dunning_queue_target_lag` is null, so the dynamic table has no schedule and refreshes only
when dbt runs. A scheduled production-like run passes both explicitly, for example
`dbt build --vars '{as_of_date: "2025-08-31", dunning_queue_target_lag: "1 hour"}'`; the hourly
refresh cost is in [cost-management.md](cost-management.md).

### OIDC token lifetime in CI

`snowflakedb/snowflake-actions` with `use-oidc: true` requests one GitHub OIDC token, exports
it as `SNOWFLAKE_TOKEN` for the rest of the job, and reuses an existing `SNOWFLAKE_TOKEN`
instead of refreshing it. GitHub does not document the token lifetime, and Snowflake checks the
token whenever a connection is opened, while the job opens connections for 45 minutes (one per
migration in the deploy script, then validation, dbt and the account tests). Therefore:

- `scripts/oidc_token.sh` mints a fresh token from `ACTIONS_ID_TOKEN_REQUEST_URL` with the
  audience the action configured (`SNOWFLAKE_AUDIENCE`), masks it and exports it; outside
  GitHub Actions it does nothing.
- The deploy script calls it before every `snow sql`; every workflow step that connects
  sources it first.
- dbt opens its connections at the start of a run and reuses them (`reuse_connections`, four
  threads), so the token only has to be valid while they are opened. Residual risk: a dbt run
  that needs a new connection late (a thread whose connection dropped) can still fail
  authentication; re-running the workflow is safe because every step is idempotent.

[GitHub OIDC reference](https://docs.github.com/en/actions/reference/security/oidc). Not run:
the workflow has not been executed against an account.

## Optional Snowpipe for product usage

1. Terraform creates the topic `srp-<env>-usage-landing` and the subscription
   `srp-<env>-usage-snowpipe` (output `pubsub_subscription_name`).
2. `scripts/deploy_snowflake_sql.sh DEV --gcs-bucket ... --with-snowpipe --pubsub-subscription projects/<project>/subscriptions/srp-dev-usage-snowpipe`
   creates `SRP_DEV_GCS_NOTIFY_INT` as `SRP_PROVISIONER`, grants `USAGE` to `SRP_DEV_OWNER` and
   creates `RAW.PIPE_PRODUCT_USAGE`.
3. Copy `GCP_PUBSUB_SERVICE_ACCOUNT` from the `DESC NOTIFICATION INTEGRATION` output into the
   Terraform variable `snowflake_pubsub_service_account` and apply, so that Snowflake may pull
   the subscription.
4. Check with `snowflake/operations/pipe_status.sql`. With the pipe active, do not schedule
   bulk usage loads; use them only for backfills (they re-load files the pipe already loaded,
   which CDC absorbs as duplicates).

## Rollback

Code objects: redeploy the previous Git revision of the migrations (they are `OR REPLACE`).
Data: Time Travel and clones as described in [recovery.md](recovery.md) (Standard edition:
1 day). Procedure: [runbooks/failed-deployment.md](runbooks/failed-deployment.md).

## Offline validation

```bash
uv run sqlfluff lint snowflake
uv run sqlfluff parse snowflake
bash -n scripts/deploy_snowflake_sql.sh
```

`snowflake/.sqlfluff` sets the Snowflake dialect and the placeholder templater for `<% name %>`
with sample values; a one-line `.sqlfluff` at the repository root selects the templater because
sqlfluff accepts that setting only from the working directory. Excluded rules and the reasons
are in the file; `large_file_skip_byte_limit` is raised because the load and CDC procedures
exceed sqlfluff's default 20 kB skip limit, which would otherwise skip those files silently.
sqlfluff treats `$$ ... $$` procedure bodies as opaque strings, so the SQL inside them is not
linted. On 2026-12-15 every DML statement inside the V007-V015 procedure bodies (bind variables
replaced by literals) and sample renderings of the dynamically built COPY, INFER_SCHEMA and
ALTER TABLE statements were parsed with sqlfluff's Snowflake dialect by a throwaway script,
without errors; the Scripting constructs around them (DECLARE, LET, FOR, EXCEPTION) were not. Parsing proves syntax only: object names, privileges and runtime behaviour are
unverified until the SQL runs on an account.
