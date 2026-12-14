# ADR 0005: Terraform for account and security objects, versioned SQL for data-plane objects

Status: Accepted

## Context
Snowflake objects can be provisioned with the `snowflakedb/snowflake` Terraform provider or
with SQL. In provider 2.25 the resources for roles, grants, warehouses, resource monitors,
databases, schemas, users, GCS storage integration, stages and file formats are stable,
while tables, pipes and the GCP notification integration are preview features.

## Decision
- Terraform: GCS bucket, Pub/Sub, IAM, storage integration, databases, schemas, warehouses,
  resource monitors, account roles, database roles, grants including future grants, users.
  These change rarely, need plan/review, and drift detection is valuable.
- Versioned, idempotent SQL in `snowflake/migrations/` (run with Snowflake CLI): file
  formats, stage, tables, streams, tasks, pipes, procedures, notification integration. These
  evolve with pipeline code, need `CREATE OR ALTER` / migration semantics, and several
  Terraform resources for them are preview.
- One-time bootstrap SQL creates the provisioning role `SRP_PROVISIONER` and grants it to named
  administrators. Terraform runs interactively as one of them (SSO or password + MFA); there
  is no Terraform service user and Snowflake Terraform does not run in CI.
- Resource monitors can only be created and assigned by `ACCOUNTADMIN`. Terraform manages them
  through a separate provider alias used by a human administrator with MFA/SSO (no stored
  key), and this can be disabled with `manage_resource_monitor = false`. Bootstrap and
  resource monitors are the only administrator steps; no workload runs as `ACCOUNTADMIN`.
- `SRP_PROVISIONER` holds `MANAGE GRANTS` (needed for grants in managed access schemas and for
  `EXECUTE TASK`) plus `CREATE DATABASE/WAREHOUSE/ROLE/USER/INTEGRATION`. That makes it a
  privileged administrator role, equivalent to `SECURITYADMIN` for access control, not a
  least-privilege role. It is therefore granted to `SECURITYADMIN` (not `SYSADMIN`), held only
  by named people, used interactively, and should be covered by a network policy and an
  authentication policy (recommended in `bootstrap.sql`).

## Consequences
- Two tools, with a clear boundary: Terraform never manages a table; SQL never creates a
  role or grant (except grants on objects it creates inside managed-access schemas, owned
  by the environment owner role).
- Future grants created by Terraform cover tables created by SQL and dbt.
- Every Terraform apply needs a person with `SRP_PROVISIONER` (and, for the resource monitor,
  an `ACCOUNTADMIN` holder). That is slower than a pipeline, and accepted: these objects
  change rarely and a compromised automation credential with `MANAGE GRANTS` would expose the
  whole account.
