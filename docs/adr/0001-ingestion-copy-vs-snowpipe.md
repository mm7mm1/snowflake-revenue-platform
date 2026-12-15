# ADR 0001: Batch COPY for billing and reference data, Snowpipe only for product usage

Status: Accepted

## Context
Four sources land in GCS with different shapes: billing events (low volume, financial,
hourly files), product usage events (many small files, continuous), CRM accounts and FX
rates (one small file per day). Snowflake offers bulk `COPY INTO` (run by a task on a
warehouse) and Snowpipe (serverless, event-driven).

Facts that drive the decision (official docs, checked 2026-12-14):
- Snowpipe is billed per GB ingested (text formats by uncompressed size), with no per-file
  fee, since 2025-12-08 for Standard/Enterprise. It needs a GCS notification integration,
  a Pub/Sub topic and a pull subscription.
- Snowpipe load history is kept 14 days; bulk COPY load metadata 64 days. They do not see
  each other's metadata, so mixing both on one prefix risks duplicate loads.
- Resource monitors cap warehouses only; Snowpipe is serverless and is not capped by them.

## Decision
- Billing events: hourly task graph running `COPY INTO` (`ON_ERROR = ABORT_STATEMENT` per
  chunk with a per-file fallback that isolates failed files; amended 2026-12-15 because
  `ON_ERROR` is documented as unreliable for CSV loads into tables with streams), followed by
  the CDC procedure. Batch boundaries are explicit, every load is recorded in
  `OPS.INGESTION_BATCHES` / `OPS.FILE_LOAD_AUDIT`, and the spend is capped by the resource
  monitor. Hourly freshness meets the financial reporting SLO.
- CRM and FX: daily task running `COPY INTO`.
- Product usage: Snowpipe auto-ingest, because files are small and continuous and the
  account health use case benefits from minutes-level latency. Each prefix is loaded by
  exactly one mechanism.

## Consequences
- Two ingestion mechanisms exist, each justified by its workload; neither is used for a
  source where the other is clearly better.
- Snowpipe spend must be watched with `PIPE_USAGE_HISTORY` and budgets (docs/cost-management.md).
- Replays for billing use `COPY ... FORCE = TRUE` safely because CDC deduplicates on
  `event_id` (ADR 0002). Snowpipe replays use `ALTER PIPE ... REFRESH` only within its 7-day
  window; older usage files are backfilled with a one-off bulk COPY into the same RAW table.
