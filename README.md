# snowflake-revenue-platform

A production-inspired revenue data platform for a fictional B2B SaaS company, built on
Snowflake, dbt, Terraform and Google Cloud Storage. All data is synthetic and generated
deterministically by this repository; no real company, customer or credential is involved.

The platform ingests billing provider events, CRM accounts, product usage and FX rates,
deduplicates and validates them with streams and tasks, models them as a dimensional
warehouse with SCD2 history, and publishes reconciled SaaS metrics (MRR movements, ARR,
GRR/NRR, cohort retention, churn, payment failures, refunds, simplified revenue recognition).

The whole pipeline also runs locally on DuckDB without any credentials. That path is a
**simulation** of the documented Snowflake semantics for development and CI; Snowflake-specific
behaviour is implemented in `snowflake/` and `terraform/` and is marked unverified until run
against a real account ([cloud-execution-plan.md](docs/cloud-execution-plan.md)).

## Architecture

```mermaid
flowchart LR
    GEN[Deterministic generator<br/>billing, CRM, usage, FX<br/>+ delivery anomalies] --> GCS[(GCS landing)]
    GCS -- "COPY INTO via tasks<br/>(billing hourly, CRM/FX daily)" --> RAW[(RAW<br/>lossless text)]
    GCS -- "Snowpipe (usage only)" --> RAW
    RAW -- "stream + CDC task<br/>MERGE on event_id" --> CLEAN[(CLEAN)]
    RAW --> Q[(QUARANTINE)]
    CLEAN -- dbt --> CORE[(CORE<br/>dims SCD2, facts)]
    CORE --> MARTS[(MARTS<br/>MRR, retention, cash)]
    MARTS --> APP[Streamlit demo]
```

Details: [architecture](docs/architecture.md), [specification](docs/specification.md),
[decision records](docs/adr/README.md).

## Key design points

- **Lossless ingestion.** JSON lines land as text with file metadata; parsing and contract
  validation happen in the CDC step, so every RAW line is accounted for as clean, duplicate or
  quarantined ([ADR 0007](docs/adr/0007-lossless-text-landing.md)).
- **Honest delivery guarantees.** At-least-once delivery, idempotent insert-only MERGE on
  `event_id`, stream offsets that advance only with the committing transaction. No end-to-end
  exactly-once claim ([ingestion-and-cdc.md](docs/ingestion-and-cdc.md)).
- **Event-time correctness.** Entity state is ordered by `(occurred_at, entity_version)`;
  late events and corrections reprocess the daily snapshot from the earliest affected date,
  so incremental runs equal a full refresh ([data-model.md](docs/data-model.md)).
- **Reconciled metrics.** Customer-level month-end MRR movements satisfy
  `closing = opening + new + reactivation + expansion - contraction - churn` exactly, in
  constant currency ([metrics.md](docs/metrics.md)).
- **Independent oracles.** Hand-calculated golden scenarios and generator ground truth
  validate the marts on every CI run ([testing.md](docs/testing.md)).
- **Least privilege.** Database roles as access roles, account roles as functional roles,
  managed access schemas, future grants, service users with key-pair or OIDC workload
  identity; no workload uses `ACCOUNTADMIN`. Provisioning uses a privileged role that only
  named administrators assume interactively with SSO/MFA
  ([security-rbac.md](docs/security-rbac.md)).
- **Cost control.** XSMALL warehouses with 60 s auto-suspend, warehouse-backed tasks capped by
  resource monitors, query tags for attribution ([cost-management.md](docs/cost-management.md)).

## Quick start (local, no credentials)

Requirements: Python 3.11, [uv](https://docs.astral.sh/uv/), optionally Terraform 1.9+.

```bash
make setup
```

```bash
make run-local
```

`run-local` generates the `small` profile (300 customers, 2024-2025), simulates COPY and
stream CDC into DuckDB, runs `dbt build` and compares the marts with the generator's ground
truth. Then:

```bash
make test test-e2e
```

```bash
make app
```

More: [local-development.md](docs/local-development.md).

## Snowflake and Google Cloud deployment

Nothing in this repository has been applied to a cloud account yet. The deployment order is:
bootstrap SQL (administrator, once) -> Terraform (`terraform/envs/dev`) -> SQL migrations
(`scripts/deploy_snowflake_sql.sh`) -> upload generated files to GCS -> resume tasks ->
`dbt build --target dev`. See [snowflake-deployment.md](docs/snowflake-deployment.md),
[terraform.md](docs/terraform.md) and the costed plan in
[cloud-execution-plan.md](docs/cloud-execution-plan.md).

## Repository layout

| Path | Contents |
|------|----------|
| `src/srp/generator` | deterministic synthetic data generator and ground truth |
| `src/srp/contracts`, `contracts/` | source data contracts (JSON Schema, CSV column contracts) |
| `src/srp/local`, `src/srp/quality` | DuckDB simulation of COPY/streams/tasks, truth verification |
| `dbt/` | dbt project (staging, intermediate, core, marts, monitoring), runs on DuckDB and Snowflake |
| `snowflake/` | migrations, CDC procedures, tasks, Snowpipe, operations, recovery lab, security, permission tests, monitoring, performance experiments |
| `terraform/` | bootstrap SQL, Snowflake environment and GCS landing modules, dev/test roots, mock-provider tests |
| `app/` | Streamlit demo on the marts |
| `tests/` | unit, golden and end-to-end tests |
| `docs/` | architecture, ADRs, contracts, metrics, RBAC, runbooks, SLOs, cost, performance |

## Documentation

- Design: [architecture](docs/architecture.md), [specification](docs/specification.md),
  [ADRs](docs/adr/README.md), [data model and ERD](docs/data-model.md),
  [data contracts](docs/data-contracts.md), [synthetic data](docs/synthetic-data.md)
- Business: [business rules](docs/business-rules.md), [metric definitions](docs/metrics.md)
- Platform: [ingestion and CDC guarantees](docs/ingestion-and-cdc.md),
  [security and RBAC](docs/security-rbac.md), [Terraform](docs/terraform.md),
  [Snowflake deployment](docs/snowflake-deployment.md)
- Operations: [testing](docs/testing.md), [failure scenarios](docs/failure-scenarios.md),
  [recovery](docs/recovery.md), [SLIs and SLOs](docs/slo.md), [runbooks](docs/runbooks/),
  [performance methodology](docs/performance.md), [cost management](docs/cost-management.md)
- Status: [known limitations](docs/limitations.md), [cloud execution plan](docs/cloud-execution-plan.md)

## Scope and limitations

This is a portfolio implementation, not a production system: synthetic data, no tax, no
multi-entity accounting, and revenue recognition is a straight-line simplification that is
not ASC 606 / IFRS 15 compliant. See [limitations.md](docs/limitations.md).
