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

Never edit a released `CREATE TABLE`: an existing table would silently keep the old definition.

## After the deploy

1. `snow sql -f snowflake/tests/infrastructure_validation.sql -D env=<ENV>`: warehouses,
   resource monitor assignment, managed access, future grants, task ownership. Resource
   monitor quota and service user checks are skipped (not failed) unless run as
   `SRP_PROVISIONER`.
2. `snow sql -f snowflake/tests/permission_tests.sql -D env=<ENV>`: positive and negative
   tests per role; needs a user with `SRP_<ENV>_OWNER`.
3. Resume the schedules only when the environment should run:
   `snow sql -f snowflake/operations/resume_tasks.sql -D env=<ENV>` (cost:
   [cost-management.md](cost-management.md)). Stop with `suspend_tasks.sql`.

CI (`.github/workflows/deploy-snowflake.yml`) runs `bash scripts/deploy_snowflake_sql.sh TEST`
followed by steps 1 and 2; it must provide `SRP_GCS_BUCKET`.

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
are in the file. sqlfluff treats `$$ ... $$` procedure bodies as opaque strings, so the SQL
inside them is not linted; it was parsed statement by statement with a throwaway script during
development. Parsing proves syntax only: object names, privileges and runtime behaviour are
unverified until the SQL runs on an account.
