# Security and RBAC

Names and the binding role/privilege contract are in [specification.md](specification.md)
sections 3.4-3.6. This page explains the design and its rationale. The implementation is
`terraform/modules/snowflake_environment` (roles, grants, users) and
`terraform/bootstrap/bootstrap.sql` (platform role). Nothing here has been applied to a real
account; the RBAC rules are checked offline by `terraform test` with mocked providers
(see [terraform.md](terraform.md)).

## Role model

Two layers, as recommended by Snowflake:

- **Access roles** are database roles inside `SRP_<ENV>` (`RAW_RW`, `RAW_R`, `ANALYTICS_RW`,
  `ANALYTICS_R`, `MARTS_R`). They hold object privileges and cannot leave their database,
  so dev grants can never leak into test.
- **Functional roles** are account roles `SRP_<ENV>_*`. They hold only database roles plus
  the few privileges that must sit on an account role (warehouses, integrations,
  `EXECUTE TASK`). Users get functional roles, never database roles.

```mermaid
graph BT
    subgraph db["database roles in SRP_ENV"]
        RAW_RW
        RAW_R
        ANALYTICS_RW
        ANALYTICS_R
        MARTS_R
    end
    RAW_RW --> INGEST[SRP_ENV_INGEST]
    RAW_R --> TRANSFORMER[SRP_ENV_TRANSFORMER]
    ANALYTICS_RW --> TRANSFORMER
    RAW_R --> ENGINEER[SRP_ENV_ENGINEER]
    ANALYTICS_R --> ENGINEER
    MARTS_R --> ANALYST[SRP_ENV_ANALYST]
    ANALYST --> ENGINEER
    INGEST -. dev only .-> ENGINEER
    INGEST --> OWNER[SRP_ENV_OWNER]
    TRANSFORMER --> OWNER
    ENGINEER --> OWNER
    OWNER --> SYSADMIN
    OWNER --> PROVISIONER[SRP_PROVISIONER]
    PROVISIONER --> SECURITYADMIN
    SYSADMIN --> ACCOUNTADMIN
    SECURITYADMIN --> ACCOUNTADMIN
    TRANSFORMER --> TSVC([SRP_ENV_TRANSFORM_SVC])
    PII[SRP_ENV_PII_READER<br/>Enterprise only, outside the hierarchy]
```

An arrow `A --> B` means A is granted to B (B inherits A). `SRP_<ENV>_PII_READER` is
deliberately not granted upwards, so `SYSADMIN` and `ACCOUNTADMIN` sessions do not see
unmasked PII by default.

## RBAC matrix

Object privileges are granted per schema both `ON ALL` (existing objects) and `ON FUTURE`
(objects created later).

| Database role | Schemas | Schema privileges | Object privileges |
|---|---|---|---|
| `RAW_RW` | RAW, CLEAN, QUARANTINE, OPS | USAGE; CREATE TABLE, STREAM, TASK, PIPE, PROCEDURE | tables: SELECT, INSERT, UPDATE, DELETE, TRUNCATE; views, streams: SELECT; procedures: USAGE; tasks, pipes: MONITOR, OPERATE; RAW stages and file formats: USAGE |
| `RAW_R` | RAW, CLEAN, QUARANTINE, OPS | USAGE | tables, views: SELECT; tasks, pipes: MONITOR |
| `ANALYTICS_RW` | STAGING, INTERMEDIATE, CORE, MARTS, MONITORING | USAGE; CREATE TABLE, VIEW, DYNAMIC TABLE | tables: SELECT + DML; views: SELECT; dynamic tables: SELECT, MONITOR, OPERATE |
| `ANALYTICS_R` | STAGING, INTERMEDIATE, CORE, MARTS, MONITORING | USAGE | tables, views, dynamic tables: SELECT |
| `MARTS_R` | CORE, MARTS | USAGE | tables, views, dynamic tables: SELECT |

Every database role also has USAGE on the database. `ANALYTICS_RW` additionally gets USAGE on
`OPS` and INSERT/SELECT on `OPS.DBT_RUN_RESULTS`; that grant is made by the migration that
creates the table (`snowflake/migrations/V005__ops_tables.sql`), because ADR 0005 puts grants
on SQL-created objects next to the objects.

Effective access per functional role (R = read, RW = read/write/create, - = none):

| Functional role | RAW / CLEAN / QUARANTINE / OPS | STAGING / INTERMEDIATE | CORE / MARTS | SECURITY | Warehouses | Account privileges |
|---|---|---|---|---|---|---|
| `OWNER` | owner | owner | owner | owner | owner of all three | - |
| `INGEST` | RW | - | - | - | INGEST_WH: USAGE | EXECUTE TASK |
| `TRANSFORMER` | R | RW | RW | - | TRANSFORM_WH: USAGE | - |
| `ENGINEER` | R (dev: RW via INGEST) | R | R | - | ANALYTICS_WH: USAGE, MONITOR; others: MONITOR | - |
| `ANALYST` | - | - | R | - | ANALYTICS_WH: USAGE | - |
| `PII_READER` | - | - | - | - | - | - (referenced by masking policies) |
| `SRP_SECURITY_ADMIN` (optional) | - | - | - | USAGE, CREATE TABLE (+ policies on Enterprise) | - | APPLY MASKING / ROW ACCESS POLICY (Enterprise) |

Engineers in dev inherit `INGEST` (`engineer_can_operate_ingestion = true`) so they can run
and repair pipelines; in test they are read-only. `SECURITY` has no future grants because no
functional role reads it; policies evaluate with their owner's rights.

## Ownership model

| Owner | Objects | Why |
|---|---|---|
| `SRP_PROVISIONER` | account roles, database roles, users, storage integration | Membership and external access are platform decisions; an environment owner must not be able to grant itself new users or widen `STORAGE_ALLOWED_LOCATIONS`. |
| `SRP_<ENV>_OWNER` | database, schemas, warehouses (transferred by Terraform with `COPY CURRENT GRANTS`), objects deployed by `snowflake/migrations` | One role per environment administers it; dropping or restoring an environment never needs a platform role. |
| `SRP_<ENV>_INGEST` | ingestion tasks | Tasks run with their owner's privileges; the ingestion role has exactly what loading and CDC need. |
| `SRP_<ENV>_TRANSFORMER` | dbt models | dbt replaces its own objects (`CREATE OR REPLACE` needs ownership). |
| `ACCOUNTADMIN` | `SRP_<ENV>_RM` resource monitors | Snowflake allows nothing else (see below). |

Terraform keeps managing the transferred objects because `SRP_<ENV>_OWNER` is granted to
`SRP_PROVISIONER`. The workload roles roll up to `OWNER`, so `OWNER` (and `SYSADMIN`) can
manage everything in the environment.

## Managed access and future grants

All nine schemas are `WITH MANAGED ACCESS`. Object owners (for example `TRANSFORMER` owning a
dbt table) therefore cannot grant access to their objects; only the schema owner or a role with
`MANAGE GRANTS` can. Access is decided centrally by the future grants Terraform defines, not by
whoever created a table.

Future grants are defined at schema level, not database level: schema-level future grants
take precedence for the same object type and keep each grant scoped to the layer it belongs
to. They are created right after the schemas, before any table exists, so every object built
later by SQL or dbt is covered without further grants. The matching `ON ALL` grants cover
objects that exist when a grant is (re)created; they run once and do not track later objects,
which is the job of the future grants.

## Least privilege rationale

- **Provisioner** (`bootstrap.sql`): `CREATE DATABASE`, `CREATE WAREHOUSE`, `CREATE ROLE`,
  `CREATE USER`, `CREATE INTEGRATION`, and `MANAGE GRANTS`. `MANAGE GRANTS` is needed because
  grants in managed access schemas owned by `SRP_<ENV>_OWNER` (including future grants) and
  the account privilege `EXECUTE TASK` can only be granted by the schema owner or a
  `MANAGE GRANTS` role, and because the provider hands ownership back to the provisioner on
  destroy. Since that makes the role as strong as `SECURITYADMIN` for grants, it is granted to
  `SECURITYADMIN`, not `SYSADMIN`: under `SYSADMIN` every `SYSADMIN` user would gain
  `MANAGE GRANTS`.
- **ACCOUNTADMIN** is used only by the bootstrap and by a separate provider alias for the
  resource monitors, which Snowflake restricts to `ACCOUNTADMIN` (create and warehouse
  assignment). That alias authenticates an administrator interactively (SSO or password +
  MFA), so no ACCOUNTADMIN credential is stored. Routine workloads never need it: loading,
  CDC, dbt and queries only touch objects in their own database and warehouse.
- **`EXECUTE TASK`** is granted only to `SRP_<ENV>_INGEST`, the task owner. `EXECUTE MANAGED
  TASK` is not granted, so tasks cannot become serverless and escape the resource monitor.
- **Warehouse and integration privileges** go to account roles because database roles cannot
  hold privileges on account objects. Only the stage owner (`OWNER`) has USAGE on the storage
  integration; loaders only need USAGE on the stage.
- **GCS access** uses a custom IAM role with exactly the three permissions Snowflake documents
  for loading (`storage.buckets.get`, `storage.objects.get`, `storage.objects.list`), bound on
  the bucket only. Snowflake uses one GCS service account for all storage integrations of an
  account, so the dev and test buckets are both readable by it; environment isolation comes
  from each integration's `STORAGE_ALLOWED_LOCATIONS` and from which role has USAGE on it.
- **Service users** get one functional role each and `DEFAULT_SECONDARY_ROLES` = none, so a
  session cannot silently combine roles.
- **Read-only analytics:** `ANALYST` (also used by Streamlit) holds only `MARTS_R` and the
  analytics warehouse. It cannot see RAW, CLEAN, QUARANTINE, OPS, STAGING or INTERMEDIATE; a
  `terraform test` run asserts this.

## Authentication

| Principal | Method | Notes |
|---|---|---|
| `SRP_TERRAFORM_SVC` | key pair (JWT) | `TYPE = SERVICE`; private key only in `SNOWFLAKE_PRIVATE_KEY` (environment), never in files or state. |
| `SRP_<ENV>_TRANSFORM_SVC` | key pair | dbt; second key slot `rsa_public_key_2` for rotation without downtime (add key 2, switch clients, remove key 1). |
| `SRP_<ENV>_CI_SVC` (optional) | workload identity federation, `TYPE = OIDC` | Issuer `https://token.actions.githubusercontent.com`, subject `repo:<owner>/<repo>:environment:<env>`; the workflow needs `id-token: write`. No Snowflake secret is stored in GitHub. Snowflake recommends this over key pairs for CI. |
| Humans | SSO, or password + MFA | Managed outside this project (SCIM or manual); Terraform only grants roles to existing users. |
| Administrator (resource monitors) | `EXTERNALBROWSER` or `USERNAME_PASSWORD_MFA` | Enforced by a variable validation on the `account_admin` provider. |

- **Password deprecation:** Snowflake is removing single-factor passwords in phases. Phase 3
  (August-October 2026, scheduled per account) blocks passwords for `TYPE = SERVICE` users and
  single-factor passwords for people, and converts `LEGACY_SERVICE` users to `SERVICE`. By
  December 2026 it should be active on most accounts; the actual date is shown in the
  account's Strong Authentication Hub. Trial accounts are outside the MFA rollout phases. This
  project uses no passwords for non-human users, so it is unaffected.
- **Programmatic access tokens (PAT):** available for `PERSON` and `SERVICE` users, passed in
  place of a password, default lifetime 15 days (maximum 365). For service users Snowflake
  requires a network policy and a role restriction by default. They are not used here: key pairs
  and OIDC need no shared secret; a PAT would be the fallback for a tool that supports neither.

## Network policy recommendation

Attach a network policy to the service users (`service_user_network_policy` variable; Terraform
only attaches an existing policy) and to `SRP_TERRAFORM_SVC` (commented block in
`bootstrap.sql`). Restrict the Terraform and dbt users to the operator or runner egress
ranges. GitHub-hosted runner ranges are broad and change; with OIDC the subject claim already
binds the token to one repository environment, so the CI user can stay without a network
policy or move to self-hosted runners with known egress. Creating network policies is left to
the account administrator.

## Edition limitations

The project targets Standard edition. Enterprise (or higher) is required for masking
policies, row access policies, data classification, Time Travel beyond one day and
multi-cluster warehouses. Consequently:

- `SRP_<ENV>_PII_READER` and the `CREATE MASKING POLICY` / `CREATE ROW ACCESS POLICY`
  privileges on `SECURITY` are created only with `enterprise_features_enabled = true`.
- `data_retention_time_in_days` defaults to 1, the Standard maximum.
- Warehouses are single-cluster.
- Policy examples, if present, live in `snowflake/security/` and are applied only on
  Enterprise accounts. On Standard edition PII protection relies on the role model alone
  (which layers a role can read), not on column-level masking.

## What is verified

Offline only: `terraform validate` and `terraform test` with mocked providers assert managed
access on every schema, analyst isolation from RAW and intermediate layers, the database role
mapping, ownership transfers, the `EXECUTE TASK` scope, and that service users are
`TYPE = SERVICE` key-pair or OIDC users. Whether Snowflake accepts every grant (for example
inherited schema ownership combined with `MANAGE GRANTS`) is unverified until applied to a
real account.
