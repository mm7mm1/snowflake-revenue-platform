# Source data contracts

Machine-readable contracts for the four landing sources of specification section 2. They
are the shared definition between the source producers (simulated by `srp generate`), the
ingestion quarantine step and the dbt staging models.

| Source | Contract | Format |
|--------|----------|--------|
| Billing events | `contracts/billing/billing_event.schema.json` (envelope) + one schema per entity: `price`, `customer`, `subscription`, `invoice`, `payment`, `refund`; shared definitions in `common.schema.json` | JSON Schema draft 2020-12 |
| Product usage | `contracts/product/usage_event.schema.json` | JSON Schema draft 2020-12 |
| CRM accounts | `contracts/crm/crm_accounts.columns.json` | Column contract (JSON) |
| FX rates | `contracts/fx/fx_rates.columns.json` | Column contract (JSON) |

## What the contracts enforce

- Required fields, types, enums (`event_type`, `currency`, statuses, reasons), strict UTC
  timestamps `YYYY-MM-DDTHH:MM:SSZ`, integer minor-unit amounts, `quantity >= 1`, payment
  and refund `amount >= 1`, `schema_version` in {1, 2}, synthetic `@example.com` emails.
- The envelope selects the entity schema from `event_type` and requires `entity_type` to
  match it.
- `additionalProperties` is allowed everywhere: unknown fields are not violations.
- Column contracts list columns in order with type, `nullable`, `allowed_values` and the
  version that introduced the column (`customer_tier` since v2). Unknown trailing columns
  are allowed and reported (`unknown_columns: allow_and_report`).

Cross-record rules (invoice sums, cumulative refunds, entity version order) are not
expressible per record; they are tested on generated data in
`tests/unit/generator/test_generator_invariants.py` and belong to dbt tests downstream.

## Validation

```
uv run srp validate-contracts --landing data/landing            # per-source counts
uv run srp validate-contracts --file <path> --json               # one file, machine output
uv run srp validate-contracts --landing data/landing --fail-on-invalid
```

Library: `srp.contracts.Contracts` (loads and checks every schema), `validate_landing`,
`validate_file`, `check_json_line`. A record fails with exactly one reason:
`INVALID_JSON` (line does not parse) or `CONTRACT_VIOLATION: <path> <rule>` (shallowest
failing rule, e.g. `CONTRACT_VIOLATION: data.object.currency enum`). Drift (schema
version counts, v2 columns, unknown envelope fields or CSV columns) is reported separately
and never makes a record invalid. `SRP_CONTRACTS_DIR` overrides the contracts directory.

## Ownership

- The data platform team owns `contracts/`. The source system owner (billing provider
  integration, product analytics, CRM admin, treasury for FX) must agree to every change.
- A contract change ships in the same change set as the generator update that produces it
  and the staging model update that consumes it, and is announced in the release notes.

## Versioning and compatibility

- Billing events carry `schema_version`; CRM and FX are versioned by their columns
  (`versions` in the column contract).
- Within a major version only additive changes are allowed: new optional fields or
  trailing columns, new enum values only after consumers handle them. Required fields,
  types, meanings and units never change within a version.
- A breaking change (removal, rename, type or unit change, new required field) needs a new
  major version: a new schema file or `schema_version` value, both versions accepted in
  parallel for an agreed overlap, consumers migrated, then the old version retired.
- Version 2 (from 2025-03-01 in generated data) is additive: envelope `source_region`,
  subscription `collection_method`, invoice `tax_behavior`, CRM `customer_tier`.

## Consumer behaviour

- Invalid records are quarantined with their reason; the rest of the file loads. A file is
  never rejected as a whole because of one bad line.
- Unknown fields are kept in the raw payload (`VARIANT`) and surfaced by the drift check;
  staging models select explicit columns, so additions never break them.
- Consumers must not rely on field order in JSON, on line order in files, or on file
  delivery order; ordering comes from `(occurred_at, entity_version)` and FX
  `published_at`.
- The CDC gate (spec 3.2, rule 3) checks every field that staging parses or that changes a
  metric (types, enums, ranges such as `percent_off` 1..100, cross-field order such as
  `current_period_start < current_period_end`), so nothing that would fail a cast or
  silently change MRR reaches the insert-only CLEAN tables. The full schemas still check
  more (id patterns, formats of unused fields) and run offline (`srp validate-contracts`).
  `tests/unit/contracts/test_contract_parity.py` requires both to reject one mutation per
  gate rule. Rules JSON Schema cannot express (equal item intervals, period order, discount
  end after start) are implemented in `srp.contracts.validate.cross_field_problem`.
- Quarantined records are reprocessed after a fix at the source, never edited in place.
  Each record has `QUARANTINE_ID = sha256(_load_batch_id|_source_file|_source_file_row_number|error_code)`
  (hex), so re-detection (stale-stream recovery) never duplicates it and a FORCE reload
  (new batch) creates new records. Replay appends the corrected line to RAW as batch
  `replay-<source>-<ts>Z` with the original file and row and `_replay_of_quarantine_id`,
  and marks the record `RESOLUTION = 'REPLAYED'` (`'DISMISSED'` when no line is supplied).
- Retraction withdraws an accepted event: one transaction deletes the CLEAN row, inserts a
  quarantine record `ERROR_CODE = 'RETRACTED'` (resolved, `DISMISSED`) and a row in
  `OPS.EVENT_RETRACTIONS (event_id, source, occurred_at, retracted_at, reason, retracted_by)`
  with `source` = `billing_events` or `product_usage_events`. Later copies of a retracted
  event are quarantined as `RETRACTED`.
