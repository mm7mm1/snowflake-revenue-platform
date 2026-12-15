# Data model (dbt `core` and `marts`)

The binding grains and metric rules are in [specification.md](specification.md) sections 4
and 5. This page explains how the core models fit together and the rules that keep them
correct. Column-level documentation is in the dbt docs (`make docs`).

## Layers

| Schema | Models | Materialization | Notes |
|--------|--------|-----------------|-------|
| `STAGING` | `stg_*`, seeds | views (seeds are tables) | typed JSON/CSV extraction, superseded events excluded |
| `INTERMEDIATE` | `int_*` | views / tables | version history, month-end valuation, movements |
| `CORE` | `dim_*`, `fct_*` | tables, two range-replaced incrementals | contracts enforced |
| `MARTS` | `mart_*` | tables, one dynamic table on Snowflake | contracts enforced except `mart_dunning_queue` |
| `MONITORING` | `dq_*` | tables | data quality signals with warn/error tests |

## Core ERD

```mermaid
erDiagram
    dim_customer ||--o{ fct_subscription_events : "customer_key (PIT)"
    dim_customer ||--o{ fct_daily_subscription_snapshot : "customer_key (PIT, end of day)"
    dim_customer ||--o{ fct_invoices : "customer_key (PIT, invoice_date)"
    dim_customer ||--o{ fct_payments : "customer_key (PIT, attempted_at)"
    dim_customer ||--o{ fct_refunds : "customer_key (PIT, refunded_at)"
    dim_customer ||--o{ fct_daily_account_usage : "customer_key (PIT, end of day)"
    dim_subscription ||--|| fct_subscription_events : "subscription_key"
    dim_subscription ||--o{ fct_daily_subscription_snapshot : "subscription_key"
    fct_invoices ||--o{ fct_invoice_lines : invoice_id
    fct_invoices ||--o{ fct_payments : invoice_id
    fct_payments ||--o{ fct_refunds : payment_id
    dim_plan ||--o{ fct_invoice_lines : price_id
    dim_date ||--o{ fct_daily_subscription_snapshot : date_day
    dim_date ||--o{ fct_daily_account_usage : date_day

    dim_customer {
        varchar customer_key PK "md5(customer_id, valid_from); '-1' unknown"
        varchar customer_id "natural key"
        timestamp valid_from "inclusive"
        timestamp valid_to "exclusive, NULL = current"
    }
    dim_subscription {
        varchar subscription_key PK "md5(subscription_id, entity_version)"
        varchar subscription_id "natural key"
        timestamp valid_from
        timestamp valid_to
    }
    dim_plan {
        varchar price_id PK
    }
    dim_date {
        date date_day PK
    }
    fct_subscription_events {
        varchar subscription_key PK "one row per effective event"
        varchar change_type
    }
    fct_daily_subscription_snapshot {
        date date_day PK
        varchar subscription_id PK
        decimal mrr_usd
    }
    fct_invoices {
        varchar invoice_id PK "latest state"
    }
    fct_invoice_lines {
        varchar invoice_line_key PK "md5(invoice_id, line_id)"
    }
    fct_payments {
        varchar payment_id PK "one row per attempt"
    }
    fct_refunds {
        varchar refund_id PK
    }
    fct_daily_account_usage {
        date date_day PK
        varchar customer_id PK
    }
```

## Slowly changing dimensions

**`dim_subscription`** (subscription version). One version per non-superseded subscription
event, ordered by `(occurred_at, entity_version)`, valid over `[valid_from, valid_to)`. When two
events share `occurred_at`, only the higher `entity_version` can ever be the state, so the
lower one is dropped instead of producing a zero-length version. Built by
`int_subscription_versions`, which the snapshot and month-end models also use.

**`dim_customer`** (customer version). A version starts at every billing customer event and
every CRM account version linked to the customer (CRM `billing_customer_id`, billing
`crm_account_id` as fallback). Attributes of a version are the latest billing state and the
latest CRM state at `valid_from`. CRM changes dated before the billing customer existed take
effect at the customer's first billing event. Until CRM data arrives (it can be days late),
`segment` and `region` are `UNKNOWN` and `has_crm_data` is false. A single unknown member
(`customer_key = '-1'`) is the target of lookups that find no version.

**Why not dbt snapshots.** Snapshots record what dbt saw at run time, so history depends on
run timing and cannot be rebuilt after a failure, a late file or a correction. Both
dimensions are derived from retained source history (CLEAN events, all CRM rows in RAW),
so any environment can rebuild identical history from RAW at any time.

## Point-in-time join rules

| Fact | Timestamp used | Version condition |
|------|----------------|-------------------|
| `fct_subscription_events`, `fct_invoices`, `fct_payments`, `fct_refunds` | event / invoice / attempt / refund time `t` | `valid_from <= t < valid_to` |
| `fct_daily_subscription_snapshot`, `fct_daily_account_usage`, `mart_mrr_movements` | end of day `t_d = day + 1 day` | `valid_from < t_d <= valid_to` |

The end-of-day rule is the same one used for subscription state (spec 5.1), so a daily row
always describes the state "just before midnight". Facts keep the natural key next to the
surrogate key so that current-state reporting can join on `customer_id` with
`is_current = true` instead.

## Incremental models

`fct_daily_subscription_snapshot` and `fct_daily_account_usage` are range-replaced
(spec 4.1) by the project's own incremental strategy `range_replace`
(`dbt/macros/range_replace.sql`):

1. while the model compiles, `incremental_reprocess_from` computes `reprocess_from` once and
   writes it into the SQL as a literal;
2. dbt builds all days `>= reprocess_from` into a temporary table; a failure here leaves the
   fact untouched;
3. one transaction deletes **every** stored day `>= reprocess_from` and inserts the new rows.

A day whose rows all disappeared (late cancellation, retraction) is deleted too, which
`delete+insert` on the keys of the new rows would not do. The delete boundary is read back
from the compiled SQL, never recomputed, because CDC can commit between the two steps.

Why one scripting block on Snowflake. dbt-snowflake connects with autocommit and creates the
temporary relation between the pre-hooks and the insert; DDL commits an open transaction, so
the former pre-hook delete was always committed on its own and a failed or slow insert left
days missing. Sending `begin; delete; insert; commit;` as separate statements is not enough
either: after a failed insert the transaction stays open in a session that dbt reuses, and
the DDL of the next model would commit the delete. The block rolls back and re-raises.
The behaviour is tested on DuckDB (`tests/e2e/test_atomic_publication.py`) and **not yet
verified on Snowflake**; the procedure is in
[cloud-execution-plan.md](cloud-execution-plan.md#verifying-atomic-publication).

`reprocess_from` is the minimum of the earliest business date of rows loaded after the
stored watermark of each change source, the earliest stored day whose `customer_key` is no
longer the one `dim_customer` assigns, the day after the last stored day, and
`as_of_date - lookback_days`. Change sources (macro `change_sources.sql`):

| Fact | Change source | Watermark column |
|------|---------------|------------------|
| snapshot | billing rows of `OPS.EVENT_RETRACTIONS` (date = `occurred_at`, clock = `retracted_at`) | `retraction_watermark` |
| usage | usage rows and billing rows of `OPS.EVENT_RETRACTIONS`, one watermark per CDC source | `retraction_watermark`, `billing_retraction_watermark` |
| snapshot | subscription and customer events (billing CDC clock) | `source_watermark` |
| usage | usage events (usage CDC clock); customer events (billing CDC clock) | `source_watermark`, `billing_watermark` |
| both | CRM accounts (load clock) | `crm_watermark` |

Both facts store the point-in-time `customer_key`, so everything that rewrites customer
history has to recompute them:

- **Retracted customer events.** Until 2026-12-15 the usage fact watched only usage
  retractions, so retracting a customer event left keys of a version that no longer existed
  (found by an external review: incremental kept the old key, a full refresh produced `-1`).
  `OPS.EVENT_RETRACTIONS` does not store the entity type, so any billing retraction widens the
  range; for an unrelated invoice the recomputed rows are identical.
- **Versions older than their cause.** When CRM links an account to a customer late, every
  earlier version of the account becomes customer history, so keys change on days before the
  date of the row that arrived. No watermark can express that; the key comparison above does
  (one scan of three columns of the fact joined to `dim_customer`).

A watermark column that the stored table does not have yet counts as "nothing seen", and
`on_schema_change = 'append_new_columns'` adds it, so a fact built before
`billing_retraction_watermark` existed corrects itself in its next incremental run without
`--full-refresh`. Rows before the recomputed range keep null in the new column; the
watermark is the maximum over the table, so that has no effect.

Watermarks are kept per writing process because commit order across writers is not
monotonic. Rows are re-read from `watermark_safety_minutes` before the stored watermark:
60 on Snowflake (a CDC commit can become visible after a later timestamp was read), 0
locally (single process; it also lets the e2e tests prove that change detection, not the
margin, picks the date). Changing a planning rate or the MRR formula requires
`--full-refresh`. The models log `incremental_reprocess_from(<relation>) = <date>`, which
`tests/e2e` parses and compares with the earliest changed date computed from the data.

Why incremental at all (review M8): the snapshot is subscriptions x days (about 22M rows
at the production profile of 30k customers over two years) and is rebuilt daily; a table
rebuild rescans every day for every run while the consumers need recent days. The cost
argument is an estimate, not a measurement: it has not been measured on Snowflake. The
risk side is covered by tests: every incremental e2e step must equal a full refresh, and a
mutation check (dropping a change source) makes them fail. If measurement shows a table
rebuild is cheap enough, switching both models to `table` removes the hook and watermarks
without changing any downstream model.

## Double-counting safeguards

- CLEAN holds one row per `event_id`; staging excludes every superseded event.
- Entity snapshots, not deltas: invoice lines come from the **latest** invoice snapshot only
  (each invoice event repeats the full line array); payments, refunds and prices use the
  latest snapshot per id.
- MRR is computed per subscription state and aggregated to customer level before movements
  are classified, so plan or subscription switches are expansion/contraction, never
  churn + new.
- Movement identity `closing = opening + new + reactivation + expansion - contraction - churn`
  and `opening(m) = closing(m-1)` are error-severity tests. Movements are derived from
  closing and opening, so these hold by construction: they are regression guards against
  NULLs, gaps and refactoring mistakes, not proof of correctness. Correctness comes from the
  independent oracles in `srp verify-local` and the golden scenarios (docs/testing.md).
- Amounts are kept in minor units next to USD values. In-source checks compare minor units
  exactly (invoice lines vs invoice total); `srp verify-local` compares USD with the
  tolerances in docs/metrics.md. USD values from different rate policies (planning vs spot)
  are never added together.
- Contracts and primary-key tests on every fact grain; on DuckDB the declared primary keys
  are enforced, on Snowflake only `NOT NULL` is enforced, which is why the grain tests stay.
