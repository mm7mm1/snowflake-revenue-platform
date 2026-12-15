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
(objects created later). Procedures are the exception: see
[Procedure privileges](#procedure-privileges).

| Database role | Schemas | Schema privileges | Object privileges |
|---|---|---|---|
| `RAW_RW` | RAW, CLEAN, QUARANTINE, OPS | USAGE; CREATE TASK in OPS only | tables, views: SELECT; OPS streams: SELECT; five routine OPS procedures: USAGE (granted by the migrations); OPS tasks, RAW pipes: MONITOR, OPERATE. No INSERT, UPDATE, DELETE, TRUNCATE, stage or file format privileges |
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
| `INGEST` | R + run tasks and load/CDC procedures (writes only through owner's rights procedures) | - | - | - | INGEST_WH: USAGE | EXECUTE TASK |
| `TRANSFORMER` | R | RW | RW | - | TRANSFORM_WH: USAGE | - |
| `ENGINEER` | R (dev: also run tasks and routine procedures via INGEST) | R | R | - | ANALYTICS_WH: USAGE, MONITOR; others: MONITOR | - |
| `ANALYST` | - | - | R | - | ANALYTICS_WH: USAGE | - |
| `PII_READER` | - | - | - | - | - | - (referenced by masking policies) |
| `SRP_SECURITY_ADMIN` (optional) | - | - | - | USAGE, CREATE TABLE (+ policies on Enterprise) | - | APPLY MASKING / ROW ACCESS POLICY (Enterprise, optional bootstrap block) |

Engineers in dev inherit `INGEST` (`engineer_can_operate_ingestion = true`) so they can run
tasks and call the load and CDC procedures; in test they are read-only. Replay, retraction and
direct repairs of RAW, CLEAN or QUARANTINE (truncate and reprocess, manual fixes) need
`SRP_<ENV>_OWNER`, so they are deliberate and visible in the query history as that role.

`INGEST` writes nothing directly: the tasks it owns call owner's rights procedures, which run
as `SRP_<ENV>_OWNER`. A leaked `INGEST` session can trigger loads and CDC (idempotent) but cannot
insert, delete or truncate in the ingestion layer, read the stage, retract or replay events, or
consume a stream (consumption needs DML). `SELECT` on the OPS streams is kept on the assumption that the task
owner needs it for `SYSTEM$STREAM_HAS_DATA` in the triggered usage task; Snowflake does not
document the privilege. Terraform tests and `snowflake/tests/permission_tests.sql`
(`ingest_inserts_raw`, `ingest_deletes_clean`, ... expected `DENIED`) assert this.

### Procedure privileges

Every OPS procedure runs `EXECUTE AS OWNER`, so `USAGE` on it is the right to act as
`SRP_<ENV>_OWNER` within its body. `USAGE` is therefore granted per procedure, in the migration
that creates it, and never `ON ALL` or `ON FUTURE`.

| Procedure | Purpose | Callable by |
|---|---|---|
| `SP_LOAD_SOURCE`, `SP_LOAD_REFERENCE_DAILY` | routine load, backfill | `INGEST` (dev: `ENGINEER`), `OWNER` |
| `SP_CDC_BILLING_EVENTS`, `SP_CDC_PRODUCT_USAGE_EVENTS` | routine CDC | `INGEST` (dev: `ENGINEER`), `OWNER` |
| `SP_RECORD_TASK_GRAPH_RUN` | task graph finalizer | `INGEST` (dev: `ENGINEER`), `OWNER` |
| `SP_REPLAY_QUARANTINE` | operator: resubmit corrected lines | `OWNER` |
| `SP_RETRACT_EVENT` | operator: remove an accepted event | `OWNER` |

Until 2026-12-15 Terraform granted `USAGE` on all existing and future OPS procedures to
`RAW_RW`. By inheritance `INGEST` (and `ENGINEER` in dev) could call `SP_RETRACT_EVENT` and
delete accepted events from CLEAN, which contradicted the model above (external review). The
Terraform grants are removed, V012 and V015 revoke what they left behind, and the order for an
existing environment is in
[snowflake-deployment.md](snowflake-deployment.md#upgrading-an-environment-with-schema-wide-procedure-grants).

Checks: the Terraform test `no_role_gets_procedures_by_schema`;
`tests/unit/snowflake/test_procedure_grants.py`, which fails for any new procedure that is not
classified as routine or operator; `procedure_grantees` in
`snowflake/tests/infrastructure_validation.sql`; and allowed and denied calls per role in
`snowflake/tests/permission_tests.sql`. Only the first two have been run.

Policy grants: `SECURITY` is a managed access schema owned by `SRP_<ENV>_OWNER`, so only that
role (or a `MANAGE GRANTS` role) can grant privileges on the policies in it, even though
`SRP_SECURITY_ADMIN` owns them. `snowflake/security/01` and `02` therefore issue `GRANT APPLY
ON ... POLICY ... TO ROLE SRP_<ENV>_TRANSFORMER` as `SRP_<ENV>_OWNER`
([managed access](https://docs.snowflake.com/en/user-guide/security-access-control-configure#creating-managed-access-schemas)). `SECURITY` has no future grants because no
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

## Privilege rationale

- **Provisioner is a privileged administrator role, not a least-privilege one.**
  `bootstrap.sql` grants `SRP_PROVISIONER` `CREATE DATABASE`, `CREATE WAREHOUSE`,
  `CREATE ROLE`, `CREATE USER`, `CREATE INTEGRATION` and `MANAGE GRANTS`. `MANAGE GRANTS` is
  needed because grants in managed access schemas owned by `SRP_<ENV>_OWNER` (including future
  grants) and the account privilege `EXECUTE TASK` can only be granted by the schema owner or a
  `MANAGE GRANTS` role, and because the provider hands ownership back to the provisioner on
  destroy. With `MANAGE GRANTS` the role can grant any privilege on any object in the account,
  including to itself, so it is as strong as `SECURITYADMIN` for access control. Consequences:
  it rolls up to `SECURITYADMIN`, not `SYSADMIN` (under `SYSADMIN` every `SYSADMIN` user would
  gain `MANAGE GRANTS`); it is granted only to named administrators (`TYPE = PERSON`) who run
  Terraform interactively with SSO (`EXTERNALBROWSER`) or password + MFA
  (`USERNAMEPASSWORDMFA`), enforced by a variable validation; there is no Terraform service
  user and no stored key, and Terraform for Snowflake does not run in CI. `bootstrap.sql`
  recommends a network policy and an authentication policy for these administrators.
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
| Terraform (default provider) | `EXTERNALBROWSER` or `USERNAMEPASSWORDMFA` | A named administrator holding `SRP_PROVISIONER` (`snowflake_provisioner_user`); validated in `terraform/envs/*/variables.tf`. No service user, no key. |
| `SRP_<ENV>_TRANSFORM_SVC` | key pair | dbt; second key slot `rsa_public_key_2` for rotation without downtime (add key 2, switch clients, remove key 1). |
| `SRP_<ENV>_CI_SVC` (optional) | workload identity federation, `TYPE = OIDC` | Issuer `https://token.actions.githubusercontent.com`, subject `repo:<owner>/<repo>:environment:<env>` (a Terraform validation rejects branch, pull request and wildcard subjects, so only the approval-gated GitHub environment can assume the user); the workflow needs `id-token: write`. No Snowflake secret is stored in GitHub. Each Snowflake step mints a fresh token (`scripts/oidc_token.sh`), see [snowflake-deployment.md](snowflake-deployment.md). |
| Humans | SSO, or password + MFA | Managed outside this project (SCIM or manual); Terraform only grants roles to existing users. |
| Administrator (resource monitors) | `EXTERNALBROWSER` or `USERNAMEPASSWORDMFA` | Enforced by a variable validation on the `account_admin` provider (provider value names: [authenticator](https://registry.terraform.io/providers/snowflakedb/snowflake/latest/docs#authenticator)). |

**CI user and `OWNER` (TEST only).** `deploy-snowflake` runs the migrations, which create
objects as `SRP_TEST_OWNER`, so in TEST `ci_granted_roles = ["TRANSFORMER", "OWNER"]`. That gives
the workflow full control of `SRP_TEST`, which is accepted only because the GitHub environment
`snowflake-test` requires reviewers and allows `main` only, and TEST is disposable. DEV keeps
the default `["TRANSFORMER"]`; DEV and PROD migrations are run by a person.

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
only attaches an existing policy) and to the holders of `SRP_PROVISIONER` (commented block in
`bootstrap.sql`, together with an authentication policy that allows only SSO or password with
MFA enrolment). Restrict the administrators and the dbt user to operator or runner egress
ranges. GitHub-hosted runner ranges are broad and change; with OIDC the subject claim binds the
token to one repository environment, so the CI user can stay without a network policy or move
to self-hosted runners with known egress. Creating network and authentication policies is left
to the account administrator.
[CREATE NETWORK POLICY](https://docs.snowflake.com/en/sql-reference/sql/create-network-policy),
[CREATE AUTHENTICATION POLICY](https://docs.snowflake.com/en/sql-reference/sql/create-authentication-policy).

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
mapping, ownership transfers, the `EXECUTE TASK` scope, that `RAW_RW` has no DML or
`TRUNCATE`, that no role gets procedures by schema, the OIDC subject format, interactive provisioner authentication, and that service
users are `TYPE = SERVICE` key-pair or OIDC users. Whether Snowflake accepts every grant (for example
inherited schema ownership combined with `MANAGE GRANTS`) is unverified until applied to a
real account.
