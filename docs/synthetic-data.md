# Synthetic data generator

`srp generate` writes the landing zone of specification section 2 and the ground truth of
section 9. Code: `src/srp/generator/`. Everything is synthetic: generated names, `ACC-` /
`cus_` identifiers and `@example.com` addresses.

```
uv run srp generate --profile small --seed 42 --start 2024-01-01 --end 2025-12-31 \
  --landing data/landing --truth data/truth [--clean] [--no-anomalies]
```

- `--clean` removes the generator's own previous output (the four source directories,
  `_manifests/` and the five truth files) before writing. Without it the command refuses to
  write into a non-empty target (exit code 2), so two datasets are never mixed.
- `--no-anomalies` skips the delivery anomalies; the landing zone is then fully
  contract-valid. Business truth is identical with and without anomalies.
- `--schema-change-date` (default 2025-03-01) is when schema v2 starts.

## Design

1. **Business simulation** (`simulator.py`): a discrete-event simulation (heap ordered by
   `(timestamp, sequence)`) applies the rules of spec section 6 to subscriptions, invoices,
   payments and refunds and emits full-snapshot events with per-entity `entity_version`.
   Every subscription event also records the state used for truth (status, items,
   discount window), so truth comes from simulation state, not from replaying events.
2. **Side sources**: CRM accounts (`crm.py`), spot FX (`fx.py`), product usage (`usage.py`).
3. **Delivery** (`delivery.py`): batches clean events into files and injects anomalies.
4. **Writers** (`generate.py`, `landing.py`): files, `_manifests/deliveries.jsonl` in delivery
   order, and `data/truth/`.

Choices that the specification leaves open:

| Topic | Behaviour |
|-------|-----------|
| Billing files | One file per emission day, delivered next day 00:05-00:20Z, split above 5,000 lines |
| Usage files | Hourly, delivered 61-70 minutes after the hour; generated only for the last `usage_days` of the window |
| CRM files | One export per day (header-only when nothing changed), delivered next day around 02:00Z; 30% of accounts reach CRM 1-5 days after the billing customer (`crm_account_id` null until a `customer.updated`) |
| FX | Weekday files `fx_rates_<D>.csv` published 16:00Z; integer micro-unit random walk around EUR 1.09 and GBP 1.27 |
| Prices | Immutable; growth list price rises on 2025-07-01 through new `_v2` prices (old ones `active=false`), existing subscriptions keep their price |
| Trials | First subscription only; no invoice until `trial_end` |
| Discounts | `WELCOME20` on monthly subscriptions only, starting with the first paid period; annual subscriptions that draw a discount get `PARTNER10` |
| Upgrades | Immediate, proration lines (credit old, charge new, undiscounted), invoice `subscription_update`, at most one per month and none in the last 8 days of a period |
| Dunning | Attempt 60 s after invoice; retries 3, 5 and 7 days after the first attempt; 5% of dunning customers cancel voluntarily (invoice `void`) |
| Reactivation | 25% of churned customers, 30-180 days later, new subscription without trial |
| Schema v2 | Events emitted from the change date carry `schema_version = 2`, envelope `source_region`, subscription `collection_method`, invoice `tax_behavior`; CRM files gain `customer_tier` |

## Profiles

| Profile | Customers | Usage days | Measured run time (Apple silicon laptop) |
|---------|-----------|------------|-------------------------------------------|
| tiny | 25 | 14 | well under 1 s |
| small | 300 | 60 | about 1.3 s |
| medium | 3,000 | 90 | about 14 s |
| large | 30,000 | 90 | not measured |

## Anomaly catalogue

Each anomaly is recorded in `truth/anomalies.csv` with the file, the event id where there is
one, and the expected handling code. The count for each type is
`max(1, round(rate x population))`, so every type is present even in `tiny`.

| Type | Rate | Population | Injection |
|------|------|------------|-----------|
| `DUPLICATE_EVENT` | 1.5% billing, 1.5% usage | lines | Identical copy in the same file or the next one |
| `DELAYED_EVENT` | 1% | billing lines | Moved 1-3 files later |
| `OUT_OF_ORDER_WITHIN_FILE` | 25% | billing files with 2+ lines | Lines shuffled |
| `INVALID_JSON` | 0.2% billing, 0.1% usage | lines | Extra truncated copy of a line |
| `CONTRACT_VIOLATION` | 0.2% billing, 0.05% usage | lines | Extra corrupted copy under a new event id (missing `occurred_at`, unknown event type, bad timestamp, negative quantity, currency JPY, fractional amount, zero refund; usage: missing `customer_id`, bad `received_at`) |
| `HISTORICAL_CORRECTION` | 1% | subscription events at least 6 days before the window end | Original slot carries a wrong snapshot (quantity +1..5) under a new id; the true event keeps its clean id and arrives 5-30 days later with `supersedes_event_id`; 20% are two-step chains |
| `LATE_FILE` | 2% billing, 1% usage | files | Delivered 1-20 days later |
| `DUPLICATE_FILE` | 1% billing, 0.5% usage | files | Same path re-delivered 1-72 h later |
| `RENAMED_REDELIVERY` | 0.5% | billing files | Same content under a new name 1-48 h later |
| `SCHEMA_DRIFT` | once per source | first v2 billing file and CRM file | Additive v2 fields / column |
| `FX_RESTATEMENT` | 2% | currency-days | First publication off by 20-200 bp; true value restated 1-3 weekdays later |

After dedup on `event_id`, removal of invalid records and exclusion of superseded events,
the anomalous landing zone resolves to exactly the clean event stream. Tests prove this by
replaying the landing zone through `tests/golden/mrr_oracle.py`.

## Determinism

- Randomness only from `random.Random("srp:<seed>:<stream>")` with fixed streams
  (business, fx, usage, crm, delivery-billing, delivery-usage), so changing one source does
  not shift another. No wall clock, no hash or set iteration order, sorted file writes.
- Same seed, profile and window give byte-identical files
  (`tests/unit/generator/test_generator_determinism.py` compares SHA-256 of every file).
- Money is integer minor units; MRR uses exact integer division with ROUND_HALF_UP to 6
  decimals; planning rates are one constant, `PLANNING_RATES_TO_USD` in
  `src/srp/generator/config.py`, tested against `dbt/seeds/fx_planning_rates.csv`.

## Ground truth

Written from simulation state (spec section 9): `customer_month_end_mrr.csv`,
`monthly_cash.csv` (invoiced non-void invoices by invoice date, succeeded payments, refunds,
converted at the spot rate of the day with forward fill, exact to 8 decimals),
`payment_attempts_monthly.csv`, `anomalies.csv`, `scenario_catalog.csv`.

## Committed sample

`data/samples/` holds a tiny-profile run (about 0.7 MB, 779 files) over a window that
contains the schema change and the growth price change. Regenerate with:

```
uv run srp generate --profile tiny --seed 42 --start 2025-01-01 --end 2025-08-31 \
  --landing data/samples/landing --truth data/samples/truth --clean
```

`tests/unit/generator/test_generator_cli.py` fails if the committed sample differs from
this command's output.
