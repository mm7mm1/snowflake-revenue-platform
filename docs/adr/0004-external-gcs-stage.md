# ADR 0004: External GCS stage with a storage integration

Status: Accepted

## Context
Source files are produced outside Snowflake. Options: internal stage (PUT from a client),
external stage on GCS, external tables / Iceberg.

## Decision
External stage `RAW.LANDING_STAGE` on `gcs://<bucket>/landing/` through storage integration
`SRP_<ENV>_GCS_INT`.
- Producers write to object storage without Snowflake credentials; the landing zone is the
  replay source of truth (versioning on, 90-day lifecycle).
- The storage integration uses a Snowflake-managed GCP service account; no keys are stored.
  The integration is restricted to the landing prefix, and the bucket grants that account
  read-only access.
- Internal stages would require every producer to hold Snowflake credentials and would
  couple file retention to Snowflake storage billing.
- External tables or Iceberg are not used: data is loaded once and queried many times, and
  query performance on native tables is better; there is no multi-engine requirement.

## Consequences
- GCP and Snowflake are both provisioned by Terraform (ADR 0005).
- Local development replaces GCS with `data/landing/` using the same layout.
