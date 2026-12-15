# ADR 0009: DuckDB simulation for credential-free development and CI

Status: Accepted

## Context
Reviewers and CI must be able to run the pipeline without a Snowflake account or GCP project.

## Decision
A Python simulation of the ingestion layer on DuckDB (file registry instead of COPY load
metadata, offset table instead of streams, one DuckDB transaction for CDC) and the same dbt
project on dbt-duckdb. Generator ground truth and hand-calculated golden scenarios validate
the result.

## Consequences
- Financial logic, dedup, ordering, corrections and incremental behaviour are tested on every
  commit.
- Snowflake-only behaviour (Snowpipe, tasks, Time Travel, cloning, RBAC, policies,
  performance) is not proven by the simulation; it is implemented in `snowflake/` and
  `terraform/` and listed as unverified until executed (docs/cloud-execution-plan.md).
- Cross-adapter macros add some indirection to the dbt code.
