# Architecture Decision Records

Each record states the context, the options considered, the decision and its consequences.
Status values: Accepted, Superseded, Proposed.

| ADR | Decision | Status |
|-----|----------|--------|
| [0001](0001-ingestion-copy-vs-snowpipe.md) | Batch COPY for billing and reference data, Snowpipe only for product usage | Accepted |
| [0002](0002-cdc-streams-tasks-vs-dynamic-tables.md) | Streams and tasks for RAW to CLEAN CDC; dynamic table only for the dunning queue | Accepted |
| [0003](0003-dbt-for-modelling.md) | dbt Core for modelling, native SQL only below the CLEAN layer | Accepted |
| [0004](0004-external-gcs-stage.md) | External GCS stage with a storage integration | Accepted |
| [0005](0005-terraform-vs-sql-provisioning.md) | Terraform for account and security objects, versioned SQL for data-plane objects | Accepted |
| [0006](0006-dimensional-model.md) | Kimball star schema with SCD2 and a daily snapshot fact | Accepted |
| [0007](0007-lossless-text-landing.md) | Land JSON as text, parse and quarantine in CDC | Accepted |
| [0008](0008-currency-policy.md) | Constant-currency MRR, spot rates for cash | Accepted |
| [0009](0009-local-simulation-path.md) | DuckDB simulation for credential-free development and CI | Accepted |
| [0010](0010-warehouse-backed-tasks.md) | Warehouse-backed tasks instead of serverless tasks in dev/test | Accepted |
| [0011](0011-orchestration.md) | Snowflake tasks for ingestion, scheduled CI job for dbt | Accepted |
