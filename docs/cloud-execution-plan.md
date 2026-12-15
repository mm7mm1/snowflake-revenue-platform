# Cloud execution plan

Everything below is prepared but **not executed**. It needs a personal Snowflake account and
a personal Google Cloud project, and explicit approval before any step that creates
resources or consumes credits. Steps are ordered so that each one verifies a claim the local
simulation cannot prove.

## Prerequisites

| Item | Notes |
|------|-------|
| Snowflake account | personal account on Google Cloud, Standard edition is enough; Enterprise only for the optional policies in `snowflake/security/` |
| Region alignment | GCS bucket in the same GCP region as the Snowflake account, so loading does not incur cross-region egress |
| Google Cloud project | personal project with billing; use a dedicated `gcloud` configuration (`gcloud config configurations create srp-personal`) so no other project is touched |
| Authentication | Terraform: a named administrator user with SSO or MFA holding `SRP_PROVISIONER` (no stored key). Transform service user: RSA key pair generated locally and stored outside the repository. CI: OIDC workload identity, no secret |
| Tools | Terraform >= 1.9, Snowflake CLI >= 3.11, `uv` |

## Steps

| # | Step | Role / tool | Verifies | Est. credits |
|---|------|-------------|----------|--------------|
| 1 | Run `terraform/bootstrap/bootstrap.sql` | administrator, once | provisioning role exists with only the documented privileges and is granted to the named administrators only | ~0 |
| 2 | `terraform apply` in `terraform/envs/dev` (GCS bucket, Pub/Sub, IAM, storage integration, database, schemas, warehouses, roles, grants, users); resource monitor through the `account_admin` alias | Terraform | provider resources and grants are accepted; managed access with inherited ownership works | ~0 (cloud services) |
| 3 | `scripts/deploy_snowflake_sql.sh DEV --gcs-bucket <bucket>` | `SRP_DEV_OWNER` | migrations are valid and idempotent (run twice; second run changes nothing) | ~0.05 |
| 4 | `snowflake/tests/infrastructure_validation.sql` and `permission_tests.sql` as each role | engineer, analyst, transformer, ingest | positive and negative permission tests pass, including that only `OWNER` can call replay and retraction; warehouses and monitor are configured as declared | ~0.05 |
| 4a | `snowflake/tests/atomic_publication_test.sql` ([procedure](#verifying-atomic-publication)) | `SRP_DEV_TRANSFORMER` | the block that publishes the daily facts is accepted, commits as a whole and rolls back as a whole | ~0.02 |
| 5 | `uv run srp generate --profile small`, upload `data/landing` to the bucket | `gcloud storage cp` (personal configuration) | files land with the documented layout | 0 |
| 6 | `EXECUTE TASK OPS.T_INGEST_BILLING_ROOT` and `OPS.T_INGEST_REFERENCE_DAILY` | `SRP_DEV_INGEST` | COPY metadata columns, per-file isolation after a failed chunk COPY (`ON_ERROR = ABORT_STATEMENT`), CRM managed schema evolution (`OPS.SCHEMA_EVOLUTION_LOG`), CDC transaction and contract gate; CLEAN/QUARANTINE counts equal the local simulation for the same seed | ~0.1 |
| 7 | `dbt build --target dev`, then compare `mart_mrr_monthly` and customer month-end MRR with `data/truth` | `SRP_DEV_TRANSFORMER` | Snowflake branches of the cross-database macros, contracts, query tags, dynamic table creation (no `target_lag` in dev: refreshed by each dbt run, no background refresh cost); results equal ground truth | ~0.2 (2 builds) |
| 8 | Failure drills: re-upload a file (same and new name), upload a corrupt file next to good ones, add a CRM column, raise inside CDC, replay quarantine, retract an event, recreate a stream with `stream_recovery.sql`, run a second incremental `dbt build` after late files, make the insert of a daily fact fail ([procedure](#verifying-atomic-publication)) | ingest, owner, transformer | load metadata dedup, corrupt file `LOAD_FAILED` while the rest loads, column logged, rollback of stream offset, idempotent replay, retraction and recovery | ~0.3 |
| 9 | Recovery lab `snowflake/recovery/01`-`05`, then `99_teardown.sql` | `SRP_DEV_OWNER` | Time Travel, zero-copy clone, UNDROP, swap cutover and rollback on disposable objects only | ~0.1 |
| 10 | Optional Snowpipe: notification integration, second `terraform apply` with its service account, `--with-snowpipe` migration, upload usage files | provisioner, owner | auto-ingest from Pub/Sub, triggered CDC task | < 0.1 plus Snowpipe per-GB charge (MBs of data) |
| 11 | Resume tasks for one bounded test window (for example 8 hours), then suspend | `SRP_DEV_INGEST` | schedules, task graph finalizer, retries, monitoring queries | ~2 |
| 11a | Optional: set `dunning_queue_target_lag = '1 hour'` for the same window, then unset | `SRP_DEV_TRANSFORMER` | scheduled dynamic table refresh skips when nothing changed; measured refresh credits replace the estimate in cost-management.md | up to ~0.2 for 8 hours |
| 12 | Performance experiments `snowflake/performance/00`-`09` at default size, then `99_teardown.sql` (separate approval; clustering stays off) | `SRP_DEV_ENGINEER` | pruning, spilling, caching, full vs incremental; fills the results tables in docs/performance.md with measured values | ~1-3 |
| 13 | Optional Enterprise policies `snowflake/security/01`-`04` with `enable_enterprise_policies=true` | security admin | masking, row access, classification | ~0.1 |
| 14 | TEST environment: `terraform apply` in `terraform/envs/test`, configure the GitHub environment `snowflake-test` (required reviewer, main only, variables `SNOWFLAKE_ACCOUNT`, `SNOWFLAKE_CI_USER`, `SRP_GCS_BUCKET`), run the `deploy-snowflake` workflow | CI via OIDC | controlled deployment, workload identity federation, post-deploy validation | ~0.2 per run |
| 15 | Teardown: suspend tasks, `terraform destroy` per environment, `terraform/bootstrap/teardown.sql` | Terraform, administrator | clean removal | ~0 |

## Verifying atomic publication

The daily facts are replaced by one scripting block (`dbt/macros/range_replace.sql`). Offline
tests prove the strategy on DuckDB and the shape of the Snowflake SQL; these steps prove it on
an account. Nothing here has been run.

1. **The block itself** (step 4a): `snowflake/tests/atomic_publication_test.sql` on probe
   tables. If Snowflake rejects `BEGIN TRANSACTION` in an anonymous block, the script
   fails here, before dbt touches a fact. Fallback: an `EXECUTE AS CALLER` procedure with the
   same body, whose transaction semantics are documented.
2. **Through dbt** (part of step 8), on DEV after a successful build:
   `alter table SRP_DEV.CORE.FCT_DAILY_ACCOUNT_USAGE add column PROBE number;`, update it to 1,
   then `alter column PROBE set not null`. Record `count(*)`, `max(date_day)` and
   `hash_agg(* exclude probe)`. `dbt build --select fct_daily_account_usage` must fail with
   the NOT NULL error; the three values must be unchanged, also after a following
   `dbt build --select fct_daily_subscription_snapshot`, which runs DDL. Drop the column; the
   next build must pass.
3. **Concurrent reader:** during a build that replaces at least 30 days (retract an old event
   first), poll `select max(date_day), count(*) from CORE.FCT_DAILY_ACCOUNT_USAGE` from a
   second session once per second. Only the old and the new pair of values may appear.
4. **One transaction:** in `SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY` the `DELETE` and the
   `INSERT` of one run carry the same `TRANSACTION_ID`.

Record the result and the date in [limitations.md](limitations.md).

## Estimated cost

| Scope | Credits | At a sample price of 3 USD per credit |
|-------|---------|----------------------------------------|
| Core validation (steps 1-9) | ~1 | ~3 USD |
| Including one 8-hour task window (step 11) | ~3 | ~9 USD |
| Including performance experiments (step 12) | ~4-6 | ~12-18 USD |
| TEST environment with 10 CI deployments (step 14) | ~2 | ~6 USD |
| Google Cloud (GCS a few MB, Pub/Sub within free tier, same-region loading) | n/a | under 1 USD per month |

The price per credit depends on edition, cloud, region and contract; the figure above is a
placeholder, not a quote. Estimates are derived in [cost-management.md](cost-management.md)
from per-run assumptions (XSMALL, 60 s minimum per resume). The DEV resource monitor (20
credits per month, suspend at 100 %) caps warehouse spend; Snowpipe is serverless and is
not capped by it. Leaving tasks resumed continuously would cost about 89 credits per month
in DEV, which is why they are created suspended.

## Approval checkpoints

1. Before step 1: account, edition, region and budget confirmed.
2. Before step 11: task window length.
3. Before step 12: benchmark dataset size and warehouse sizes.
4. Before step 14: GitHub environment protection configured.
