# Terraform

Terraform provisions the account-level and security objects of each Snowflake environment
and the Google Cloud landing zone. Object names follow
[specification.md](specification.md) 3.4-3.6; the role design is in
[security-rbac.md](security-rbac.md). **Nothing has been applied to a real account or
project**: the configuration is validated and tested offline only (see Validation).

## Layout

```
terraform/
  bootstrap/
    bootstrap.sql        one-time, run by an administrator: SRP_PROVISIONER, granted to named admins
    teardown.sql         manual reverse of the bootstrap
  modules/
    snowflake_environment/   database, schemas, warehouses, resource monitor, roles, grants, users
      tests/                 terraform test with mock providers
    gcs_landing/             bucket, storage integration, IAM, Pub/Sub for Snowpipe
      tests/
  envs/
    dev/  test/          root modules: providers, backend, variables, outputs, tests
      terraform.tfvars.example
      backend.hcl.example
```

The two roots differ only through variables (`monthly_credit_quota` 20/10,
`engineer_can_operate_ingestion` true/false, `landing_bucket_force_destroy` in the
examples); retention and warehouse sizes are variables as well. Separate roots give each
environment its own state and blast radius; `SRP_PROD` is documented, not deployed.

## Versions

| Component | Constraint | Locked |
|---|---|---|
| Terraform CLI | `>= 1.9.0, < 2.0.0` (1.9 is needed for cross-variable validation) | 1.9.8 in CI |
| `snowflakedb/snowflake` | roots `~> 2.25`, modules `>= 2.25.0, < 3.0.0` | 2.25.0 |
| `hashicorp/google` | roots `~> 8.12`, modules `>= 8.12.0, < 9.0.0` | 8.12.0 |

`.terraform.lock.hcl` files are committed, so `init` installs exactly the locked versions;
upgrades are deliberate (`terraform init -upgrade`, review, commit the lock file).
Only stable Snowflake provider resources are used and `preview_features_enabled = []` is set
explicitly. `snowflake_execute` (stable) is used once, for the resource monitor assignment.

Drift limitation: the warehouses have `ignore_changes = [resource_monitor]` because the monitor
is assigned under `ACCOUNTADMIN` by `snowflake_execute`, and `snowflake_execute` does not re-run
when the account drifts. So Terraform does not notice a monitor that someone unset or changed.
The post-deployment `snowflake/tests/infrastructure_validation.sql` does: it runs as
`SRP_<ENV>_OWNER`, which Terraform grants `MONITOR` on the monitor, and fails when a warehouse is
not on `SRP_<ENV>_RM` or the monitor (quota, triggers) is not visible. Repair with
`terraform apply -replace='module.snowflake_environment.snowflake_execute.assign_resource_monitor["<WH>"]'`.

## Terraform vs SQL

Summary of [ADR 0005](adr/0005-terraform-vs-sql-provisioning.md): Terraform owns what changes
rarely and benefits from plan/review and drift detection (bucket, Pub/Sub, IAM, storage
integration, database, schemas, warehouses, resource monitors, roles, all grants on those
objects including future grants, users). Versioned SQL in `snowflake/migrations` owns the
data-plane objects that evolve with pipeline code (file formats, stage, tables, streams, tasks,
pipes, procedures) and the GCS notification integration, because the provider resources for
tables, pipes and the notification integration are still preview in 2.25.

Interface between the two:

| Terraform output / object | Used by the SQL |
|---|---|
| `landing_url`, `storage_integration_name`, USAGE on it for `SRP_<ENV>_OWNER` | `CREATE STAGE RAW.LANDING_STAGE` (run as `SRP_<ENV>_OWNER`) |
| `pubsub_subscription_name` | `GCP_PUBSUB_SUBSCRIPTION_NAME` of `SRP_<ENV>_GCS_NOTIFY_INT` |
| future grants on every read schema | access to tables, views, streams, tasks created later; procedures are granted one by one by the migration that creates them |
| `EXECUTE TASK` and INGEST_WH USAGE for `SRP_<ENV>_INGEST` | tasks owned by the ingest role |

## Authentication

- Default provider: a named administrator (`snowflake_provisioner_user`) with role
  `SRP_PROVISIONER`, interactive authentication (`snowflake_provisioner_authenticator`:
  `EXTERNALBROWSER` for SSO, default, or `USERNAMEPASSWORDMFA`; anything else fails validation).
  `SRP_PROVISIONER` is a privileged administrator role (it holds `MANAGE GRANTS`, see
  [security-rbac.md](security-rbac.md#privilege-rationale)), so it is not given to a service
  user with a stored key and Snowflake Terraform does not run in CI. No credential is stored in
  files, variables or state.
- `snowflake.account_admin` alias: role `ACCOUNTADMIN`, a named administrator, interactive
  authentication (`EXTERNALBROWSER` or `USERNAMEPASSWORDMFA`, the provider's value names:
  [authenticator](https://registry.terraform.io/providers/snowflakedb/snowflake/latest/docs#authenticator)). Used only for the resource
  monitor and its warehouse assignment, because Snowflake lets only `ACCOUNTADMIN` create
  resource monitors and assign warehouses to them. Each plan/apply with
  `manage_resource_monitor = true` therefore needs that administrator; with `false` the
  alias is unused and an administrator creates the monitor by hand:
  `CREATE RESOURCE MONITOR SRP_<ENV>_RM WITH CREDIT_QUOTA = <quota> TRIGGERS ON 75 PERCENT DO
  NOTIFY ON 90 PERCENT DO NOTIFY ON 100 PERCENT DO SUSPEND ON 110 PERCENT DO
  SUSPEND_IMMEDIATE;` followed by `ALTER WAREHOUSE <wh> SET RESOURCE_MONITOR = SRP_<ENV>_RM`
  for the three warehouses, plus `GRANT MONITOR ON RESOURCE MONITOR SRP_<ENV>_RM TO ROLE
  SRP_<ENV>_OWNER` so that the infrastructure validation can see it. With `true`, Terraform
  issues that grant itself (`resource_monitor_to_owner`).
- Google: Application Default Credentials (`gcloud auth application-default login` or
  workload identity). No key files.

## State backend

The roots declare an empty `backend "gcs" {}`; `backend.hcl` (copied from
`backend.hcl.example`, one prefix per environment) completes it at `init`. The state bucket is
created once by hand, before the first init (chicken-and-egg), for example:

```bash
gcloud storage buckets create gs://<project>-srp-tfstate --location=<region> \
  --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update gs://<project>-srp-tfstate --versioning
```

The GCS backend locks state natively. State holds object names, grants and public keys but no
private keys; restrict the bucket to the operators anyway.

## Apply order

Each step is a manual operator action; none has been executed in this repository.

1. **Bootstrap** (administrator): replace the `<platform-admin-user>` placeholder and run
   `terraform/bootstrap/bootstrap.sql` (creates `SRP_PROVISIONER` and grants it to the named
   administrators; recommended network and authentication policies are commented there).
   Deployments bootstrapped with the earlier key-pair user drop `SRP_TERRAFORM_SVC` after
   switching `snowflake_provisioner_user` to a person.
2. **State bucket** as above; copy `backend.hcl.example` and `terraform.tfvars.example`.
3. **First apply** per environment:
   ```bash
   # snowflake_provisioner_user names the administrator; a browser window opens for SSO
   terraform -chdir=terraform/envs/dev init -backend-config=backend.hcl
   terraform -chdir=terraform/envs/dev plan -out=dev.tfplan
   terraform -chdir=terraform/envs/dev apply dev.tfplan
   ```
4. **Notification integration** (SQL, as `SRP_PROVISIONER`, which has `CREATE INTEGRATION`):
   `CREATE NOTIFICATION INTEGRATION SRP_<ENV>_GCS_NOTIFY_INT ... GCP_PUBSUB_SUBSCRIPTION_NAME =
   '<pubsub_subscription_name output>'`, `GRANT USAGE ON INTEGRATION ... TO ROLE
   SRP_<ENV>_OWNER` (the pipe owner), then `DESC NOTIFICATION INTEGRATION` to read
   `GCP_PUBSUB_SERVICE_ACCOUNT`.
5. **Second apply** with `notification_service_account` set: grants that account
   `roles/pubsub.subscriber` on the subscription and `roles/monitoring.viewer` on the project.
   `CREATE PIPE ... AUTO_INGEST` fails before this step.
6. **Migrations**: `snowflake/migrations` (stage, tables, streams, procedures, tasks, pipes).

## Validation

Offline, no credentials, no backend. The `terraform` job in `.github/workflows/ci.yml` runs
fmt, both validates and `terraform test` in all four directories
(`modules/snowflake_environment`, `modules/gcs_landing`, `envs/dev`, `envs/test`):

```bash
terraform fmt -check -recursive terraform
terraform -chdir=terraform/envs/dev init -backend=false && terraform -chdir=terraform/envs/dev validate
terraform -chdir=terraform/envs/test init -backend=false && terraform -chdir=terraform/envs/test validate
terraform -chdir=terraform/modules/snowflake_environment init -backend=false && terraform -chdir=terraform/modules/snowflake_environment test
terraform -chdir=terraform/modules/gcs_landing init -backend=false && terraform -chdir=terraform/modules/gcs_landing test
terraform -chdir=terraform/envs/dev test && terraform -chdir=terraform/envs/test test
```

Results on 2026-12-15 with Terraform 1.9.8: fmt clean; both roots valid;
`snowflake_environment` 18 passed, `gcs_landing` 4 passed, `envs/dev` 4 passed, `envs/test`
4 passed. The tests use `mock_provider` blocks and `command = plan`, so they check
configuration-derived values: warehouse auto-suspend (<= 60 s, never 0), auto-resume,
timeouts, assignment of every warehouse to the monitor and its triggers, `MONITOR` on the
monitor for `OWNER`, managed access on every schema, ownership transfers, analyst isolation from
RAW and intermediate layers, no DML/`TRUNCATE`/stage access for `RAW_RW`, no schema-wide grants on procedures, future
plus `ON ALL` grants for every read schema, `EXECUTE TASK` scope, service users without a
password attribute, OIDC settings of the CI user and rejection of non-environment subjects,
interactive-only provisioner authentication, bucket hardening and the notification prefix.
Mutation check: copies of the module with auto-suspend 120, a missing monitor assignment, one
schema without managed access, `RAW_R` granted to the analyst, `MARTS_R` on RAW, or no public
key each failed the corresponding run. What the mocks cannot show is
whether Snowflake accepts each statement (privilege names on an edition, grant ordering);
that is verified only by a real `apply`. `terraform validate` cannot run inside
`modules/snowflake_environment` on its own because of the `account_admin` configuration alias;
the roots validate it.

## Cost-related settings

- Warehouses: XSMALL, `AUTO_SUSPEND = 60` (matches the 60 s minimum billed per resume; shorter
  values mostly add resumes), `AUTO_RESUME`, created suspended, `STATEMENT_TIMEOUT_IN_SECONDS` 1800/1800/600,
  `warehouse_type = "STANDARD"` set explicitly, single cluster.
- Resource monitor `SRP_<ENV>_RM` per environment on all three warehouses: monthly quota
  (dev 20, test 10), notify 75/90 %, suspend 100 %, suspend immediately 110 %. Notifications
  reach administrators who enabled them and up to five users listed in
  `resource_monitor_notify_users` (verified emails required).
- Tasks run on `SRP_<ENV>_INGEST_WH` and the ingest role has no `EXECUTE MANAGED TASK`, so
  task compute stays under the monitor. Snowpipe is serverless and not covered by any
  resource monitor; watch it with a budget (optional account-level backstop in `bootstrap.sql`).
- Landing bucket: objects deleted after 90 days, noncurrent versions after 7 days.
- Database retention 1 day (Standard maximum), which also bounds Time Travel storage.

## Cleanup and destroy

1. Drop what Terraform does not manage: `DROP INTEGRATION SRP_<ENV>_GCS_NOTIFY_INT` (outside the
   database, created by SQL). Objects inside `SRP_<ENV>` are dropped with the database.
2. `terraform -chdir=terraform/envs/<env> destroy` (the administrator authenticates for the
   resource monitor). Ownership grants are destroyed first, which hands database, schemas and
   warehouses back to `SRP_PROVISIONER` before they are dropped.
3. Data retention: `DROP DATABASE` keeps the database in Time Travel for its retention period
   (1 day, `UNDROP` possible), then in Fail-safe for 7 days for permanent tables (not
   recoverable by users, storage still billed). Export anything needed first. A new database
   with the same name can be created immediately.
4. The landing bucket is not deleted while it holds objects unless
   `landing_bucket_force_destroy = true`. Versioned objects count.
5. The custom IAM role is soft-deleted; its ID stays reserved for up to 44 days. To recreate
   the environment sooner, bump `gcs_loader_role_version`.
6. Bootstrap teardown is manual: after every environment is destroyed, an administrator runs
   `terraform/bootstrap/teardown.sql` (it starts with checks that nothing `SRP%` is left).
   Terraform cannot remove the role it runs as.
