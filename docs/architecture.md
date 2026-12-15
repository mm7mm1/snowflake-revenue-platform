# Architecture

Production-inspired design running on synthetic data. Names and contracts are defined in
[specification.md](specification.md); decisions and trade-offs in [adr/](adr/README.md).

## System context

```mermaid
flowchart LR
    subgraph Sources["Simulated sources (deterministic generator)"]
        BILL[Billing provider<br/>webhook events NDJSON]
        USAGE[Product usage<br/>events NDJSON]
        CRM[CRM accounts<br/>daily CSV]
        FX[FX rates<br/>daily CSV]
    end

    subgraph GCP["Google Cloud (personal project)"]
        GCS[(GCS landing bucket<br/>versioned, 90-day lifecycle)]
        PUBSUB[Pub/Sub topic +<br/>pull subscription]
    end

    subgraph SF["Snowflake: database SRP_ENV"]
        STAGE[RAW.LANDING_STAGE<br/>storage integration]
        RAW[(RAW<br/>lossless text + file metadata)]
        CLEAN[(CLEAN<br/>one row per event_id)]
        QUAR[(QUARANTINE)]
        OPS[(OPS<br/>audit, offsets, tasks)]
        DBT[(STAGING / INTERMEDIATE /<br/>CORE / MARTS)]
        DT[[mart_dunning_queue<br/>dynamic table]]
    end

    subgraph Consumers
        BI[Analysts<br/>SRP_ENV_ANALYST]
        APP[Streamlit demo]
    end

    BILL --> GCS
    USAGE --> GCS
    CRM --> GCS
    FX --> GCS
    GCS -- object finalize --> PUBSUB
    GCS --> STAGE
    STAGE -- "COPY INTO (hourly / daily tasks)" --> RAW
    PUBSUB -- "Snowpipe auto-ingest (usage only)" --> RAW
    RAW -- "append-only stream + CDC task (MERGE)" --> CLEAN
    RAW -- invalid / contract violations --> QUAR
    CLEAN -- dbt build --> DBT
    CLEAN --> DT
    DBT --> BI
    DBT --> APP
    RAW -.-> OPS
    CLEAN -.-> OPS
```

## Layers

| Layer | Responsibility | Technology | Guarantee |
|-------|---------------|------------|-----------|
| Landing | immutable source files, replay source | GCS (local: `data/landing/`) | versioned objects |
| RAW | every delivered line as text + file metadata | COPY INTO / Snowpipe | no line lost; file-level isolation |
| CLEAN | one validated row per `event_id` | stream + task + MERGE | idempotent, atomic with offset |
| QUARANTINE | rejected records with error codes | CDC procedure | every RAW line accounted for |
| STAGING | typed, renamed, superseded events flagged | dbt views | 1:1 with CLEAN |
| INTERMEDIATE | reusable business logic (FX, month-end MRR, movements) | dbt | financial identity tested here |
| CORE | dimensions (SCD2) and facts | dbt tables / incremental | contracts enforced |
| MARTS | metric tables for consumers | dbt tables | reconciled |

## Data flow and processing cadence

```mermaid
sequenceDiagram
    autonumber
    participant G as GCS landing
    participant T as Task graph (hourly)
    participant R as RAW.BILLING_EVENTS
    participant S as Stream (append-only)
    participant C as CDC procedure
    participant CL as CLEAN / QUARANTINE / OPS
    participant D as dbt build (scheduled CI job)
    participant M as CORE / MARTS

    T->>G: COPY INTO with METADATA$ columns, ON_ERROR = ABORT_STATEMENT (per-file retry isolates bad files)
    G-->>R: new lines (load metadata skips already-loaded files)
    T->>C: child task runs after COPY
    C->>S: INSERT INTO buffer SELECT FROM stream (consumes offset)
    C->>CL: quarantine invalid, MERGE insert-only on event_id, audit row
    Note over C,CL: one transaction: failure rolls back rows and stream offset
    D->>CL: source freshness checks
    D->>M: staging -> intermediate (identity tests) -> core -> marts
    Note over D,M: daily snapshot reprocesses from earliest changed occurred_at
```

## Environments

| Environment | Purpose | Deployed by | Data |
|-------------|---------|-------------|------|
| local | development and CI, no credentials | `make run-local` | generated `small` profile |
| `SRP_DEV` | personal Snowflake development | Terraform + SQL migrations from a workstation | generated `medium` |
| `SRP_TEST` | integration tests and deployment validation | `deploy-snowflake` workflow with approval | generated `small` |
| `SRP_PROD` | documented only, not deployed | n/a | n/a |

Each Snowflake environment has its own database, warehouses, resource monitor, roles and
service user, so dropping an environment cannot affect another.

## Cross-cutting concerns

- Security: database roles as access roles, account roles as functional roles, managed access
  schemas, future grants, key-pair or OIDC workload identity for service users, optional
  Enterprise masking and row access policies ([security-rbac.md](security-rbac.md)).
- Reliability: audit tables, quarantine, idempotent replays, stream staleness recovery,
  Time Travel based rollback ([ingestion-and-cdc.md](ingestion-and-cdc.md),
  [recovery.md](recovery.md), [slo.md](slo.md), [runbooks/](runbooks/)).
- Cost: XSMALL warehouses with 60 s auto-suspend, resource monitors, warehouse-backed tasks,
  query tags for attribution ([cost-management.md](cost-management.md)).
- Quality: data contracts at the boundary, dbt tests, financial reconciliation, ground-truth
  and golden-scenario verification ([testing.md](testing.md)).
