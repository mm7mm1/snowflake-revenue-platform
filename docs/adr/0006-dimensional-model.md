# ADR 0006: Kimball star schema with SCD2 and a daily snapshot fact

Status: Accepted

## Context
Consumers ask point-in-time financial questions (MRR at month end, by segment, by plan),
need reconciled movements, and need cash and invoice facts. Options: star schema, Data
Vault, one-big-table, activity schema.

## Decision
A star schema with:
- conformed dimensions `dim_customer` (SCD2 from CRM history), `dim_plan` (price grain;
  prices are immutable so no SCD is needed), `dim_subscription` (SCD2 over effective
  subscription state), `dim_date`;
- transaction facts for subscription events, invoices, invoice lines, payments and refunds;
- a periodic snapshot fact `fct_daily_subscription_snapshot` (subscription x day), from which
  month-end MRR and movements are derived.

Data Vault was rejected: one billing source, no multi-source integration of business keys,
and the extra hub/link/satellite layer would add joins without analytical benefit. One big
table was rejected because MRR, cash and recognition have different grains; combining them
invites double counting.

SCD2 for customers is rebuilt from retained CRM history in RAW rather than with dbt
snapshots, so history is reproducible after a full refresh or in a new environment.

## Consequences
- Facts store natural keys and point-in-time surrogate keys; joins to SCD2 dimensions use
  `valid_from <= ts < valid_to`.
- The snapshot fact is the largest table and the main subject of performance experiments.
