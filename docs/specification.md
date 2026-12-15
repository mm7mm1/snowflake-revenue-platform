# Technical Specification

This is the binding implementation contract for the platform. Every component (generator,
local simulation, Snowflake SQL, Terraform, dbt, CI) must follow the names, formats and rules
defined here. If an implementation needs to deviate, update this file in the same change.

The company, customers, plans and all data are fictional and synthetic.

## 1. Business context

A fictional B2B SaaS company ("the company") sells per-seat subscription software.

| Plan code    | Tier | Intervals      | Notes                                   |
|--------------|------|----------------|-----------------------------------------|
| `starter`    | 1    | month, year    | self-serve, SMB                         |
| `growth`     | 2    | month, year    | price increase for new subs 2025-07-01  |
| `scale`      | 3    | month, year    | mid-market                              |
| `enterprise` | 4    | year only      | sales-led                               |
| `premium_support` | 0 | month       | add-on item, never sold alone           |

- Currencies: USD, EUR, GBP. Each price exists per currency (prices are not FX-converted).
- Annual list price = 10 x monthly list price.
- Prices are immutable. A price change creates a new `price_id`; existing subscriptions keep
  their price (grandfathering).
- Reporting currency is USD.

## 2. Source systems and landing zone

All files land in an object store with the layout below. Locally the root is
`data/landing/`; in Google Cloud it is `gs://<bucket>/landing/`. The `date=` partition is the
**delivery** date of the file, not the business date of its contents.

```
landing/
  billing/events/date=YYYY-MM-DD/billing_events_<YYYYMMDDTHHMMSSZ>_<nnn>.jsonl
  product/usage/date=YYYY-MM-DD/usage_events_<YYYYMMDDTHHZ>_<nnn>.jsonl
  crm/accounts/date=YYYY-MM-DD/crm_accounts_<YYYYMMDD>.csv
  fx/rates/date=YYYY-MM-DD/fx_rates_<YYYYMMDD>.csv
  _manifests/deliveries.jsonl
```

`_manifests/deliveries.jsonl` has one line per delivered file in delivery order:
`{"path": "billing/events/date=.../file.jsonl", "delivered_at": "<ISO-8601 UTC>", "source": "billing", "records": 123}`.
Loaders may use it to replay deliveries in order up to a cut-off timestamp.

Ground truth is written outside the landing zone to `data/truth/` (see section 9).

### 2.1 Billing provider events (JSON Lines)

A simulated billing provider delivers webhook-style events in NDJSON files (one JSON object
per line, UTF-8, `\n` line endings). Delivery is **at-least-once** and **unordered**.

Envelope (all fields required unless marked optional):

```json
{
  "event_id": "evt_3f9c2a1b7d004e21",
  "event_type": "subscription.updated",
  "schema_version": 1,
  "occurred_at": "2024-03-15T10:22:31Z",
  "emitted_at": "2024-03-15T10:22:35Z",
  "entity_type": "subscription",
  "entity_id": "sub_000042",
  "entity_version": 3,
  "supersedes_event_id": null,
  "data": {
    "object": { "...": "full entity snapshot as of occurred_at" },
    "previous_attributes": { "...": "optional, changed fields only" }
  }
}
```

- `event_id`: unique per business event. Redelivered duplicates carry the same `event_id` and
  identical content.
- `occurred_at`: business-effective UTC timestamp. Ordering of entity state is defined by
  `(occurred_at, entity_version)`, never by file or arrival order.
- `emitted_at`: when the provider emitted the event (>= `occurred_at`, except corrections
  which have `emitted_at` much later than `occurred_at`).
- `entity_version`: per-entity counter (1, 2, 3, ...) increasing with `occurred_at`.
- `supersedes_event_id` (nullable): a **historical correction**. The correcting event replaces
  the superseded event entirely; it has the same `entity_id`, `occurred_at` and
  `entity_version` as the event it supersedes. Superseded events are excluded from all
  models. Chains are resolved by excluding every event that is referenced by any
  `supersedes_event_id`.
- `schema_version`: 1 until `schema_change_date` (generator config, default 2025-03-01); from
  then on events are version 2, which adds optional fields (see 2.1.7). Consumers must ignore
  unknown fields.
- `data.object` always holds the **full** entity snapshot, so state can be rebuilt from any
  single event.
- Timestamps are ISO-8601 UTC strings with `Z` suffix and second precision.
- Money is integer **minor units** (cents/pence) in the entity currency.

Event types (`event_type` -> `entity_type`):

| event_type                    | entity_type   |
|-------------------------------|---------------|
| `price.created`               | price         |
| `price.updated`               | price         |
| `customer.created`            | customer      |
| `customer.updated`            | customer      |
| `subscription.created`        | subscription  |
| `subscription.updated`        | subscription  |
| `subscription.canceled`       | subscription  |
| `invoice.finalized`           | invoice       |
| `invoice.paid`                | invoice       |
| `invoice.payment_failed`      | invoice       |
| `invoice.voided`              | invoice       |
| `invoice.marked_uncollectible`| invoice       |
| `payment.succeeded`           | payment       |
| `payment.failed`              | payment       |
| `refund.created`              | refund        |

#### 2.1.1 price object
`price_id` (`price_<plan>_<interval>_<ccy>_v<n>`), `product_id`, `plan_code`, `plan_name`,
`plan_tier` (int), `billing_interval` (`month`|`year`), `currency`, `unit_amount` (int minor
units per seat per interval), `active` (bool), `created_at`.

#### 2.1.2 customer object
`customer_id` (`cus_NNNNNN`), `crm_account_id` (`ACC-NNNNNN`, nullable), `email`
(synthetic, `@example.com` only), `name`, `currency`, `country_code` (ISO-3166 alpha-2),
`created_at`.

#### 2.1.3 subscription object
```json
{
  "subscription_id": "sub_000042",
  "customer_id": "cus_000017",
  "status": "trialing | active | past_due | canceled",
  "currency": "EUR",
  "items": [
    {"item_id": "si_000042_1", "price_id": "price_growth_month_eur_v1", "plan_code": "growth",
     "billing_interval": "month", "unit_amount": 4900, "quantity": 5}
  ],
  "discount": {"coupon_id": "WELCOME20", "percent_off": 20, "duration": "repeating",
               "duration_in_months": 3, "start": "2024-03-01T00:00:00Z",
               "end": "2024-06-01T00:00:00Z"},
  "trial_start": null, "trial_end": null,
  "current_period_start": "2024-03-01T00:00:00Z",
  "current_period_end": "2024-04-01T00:00:00Z",
  "cancel_at_period_end": false,
  "canceled_at": null, "ended_at": null,
  "cancellation_reason": null,
  "start_date": "2024-03-01T00:00:00Z",
  "created_at": "2024-03-01T00:00:00Z"
}
```
- `discount` is nullable. `percent_off` is an integer 1..100. `duration` is `forever`
  (`end` null) or `repeating` (`end` = `start` + `duration_in_months`). A discount applies to
  all items while `start <= t < end`.
- All items of a subscription share one billing interval.
- `cancellation_reason`: `customer_request` | `payment_failed` | `trial_expired` | null.

#### 2.1.4 invoice object
`invoice_id`, `customer_id`, `subscription_id`, `currency`, `status`
(`open`|`paid`|`void`|`uncollectible`), `billing_reason`
(`subscription_create`|`subscription_cycle`|`subscription_update`), `invoice_date`,
`due_date`, `period_start`, `period_end`, `lines` (array), `subtotal`, `discount_total`,
`total`, `amount_paid`, `amount_remaining`, `attempt_count`, `next_payment_attempt`
(nullable).

Line: `line_id`, `line_type` (`subscription`|`proration`), `price_id`, `plan_code`,
`quantity`, `amount` (signed int; proration credits are negative), `discount_amount`
(int >= 0), `period_start`, `period_end`, `description`.

Invariants: `subtotal = sum(lines.amount)`, `discount_total = sum(lines.discount_amount)`,
`total = subtotal - discount_total`, `amount_remaining = total - amount_paid`. Tax is out of
scope (always 0). Trials do not generate invoices. Invoices with `total <= 0` are finalized and
immediately `paid` with no payment attempt.

#### 2.1.5 payment object
`payment_id`, `invoice_id`, `customer_id`, `amount`, `currency`, `status`
(`succeeded`|`failed`), `failure_code` (`card_declined`|`insufficient_funds`|
`expired_card`|null), `attempt_number` (1..4), `attempted_at`. One event per attempt.

#### 2.1.6 refund object
`refund_id`, `payment_id`, `invoice_id`, `customer_id`, `amount` (int > 0), `currency`,
`reason` (`requested_by_customer`|`service_issue`|`duplicate`|`subscription_canceled`),
`refunded_at`. Cumulative refunds per payment never exceed the payment amount.

#### 2.1.7 schema_version 2 additions
Envelope gains optional `"source_region": "eu-west|us-east"`. Invoice objects gain optional
`"tax_behavior": "exclusive"`. Subscription objects gain optional
`"collection_method": "charge_automatically|send_invoice"`. These are additive; no field is
removed or retyped.

### 2.2 Product usage events (JSON Lines)

High-volume, small files delivered continuously (hourly in the simulation).

```json
{"event_id": "use_9a8b7c6d5e4f3a21", "event_name": "report_created",
 "occurred_at": "2024-03-15T10:22:31Z", "received_at": "2024-03-15T10:22:33Z",
 "customer_id": "cus_000017", "user_id": "usr_000017_03",
 "properties": {"feature": "reports", "duration_ms": 5321,
                "client": {"platform": "web", "app_version": "4.12.0"}}}
```
`event_name`: `login`|`dashboard_viewed`|`report_created`|`export_run`|`api_call`.
Delivery is at-least-once (SDK retries cause duplicates with identical `event_id`).

### 2.3 CRM accounts (CSV)

Daily incremental export of accounts changed that day (first export is full). Header row,
comma separated, RFC-4180 quoting, UTF-8.

v1 columns: `account_id,account_name,billing_customer_id,segment,industry,country_code,region,owner_email,employee_band,is_deleted,modified_at`

- `segment`: `SMB`|`MID_MARKET`|`ENTERPRISE`; `region`: `NA`|`EMEA`|`APAC`|`LATAM`;
  `is_deleted`: `true`|`false`; `modified_at`: ISO-8601 UTC.
- From `schema_change_date` a new trailing column `customer_tier` (`standard`|`strategic`)
  appears (unexpected schema addition).
- A CRM account may be created a few days after its billing customer (late reference data).

### 2.4 Exchange rates (CSV)

Daily file with columns `rate_date,currency,rate_to_usd,published_at` for EUR and GBP
(`amount_usd = amount_local * rate_to_usd`). No files on Saturdays/Sundays. A restatement
republishes an earlier `rate_date` with a later `published_at`; the latest `published_at`
wins.

### 2.5 Injected delivery anomalies

The generator produces clean business events first, then a delivery simulator injects:

| Anomaly | Expected platform behaviour |
|---------|-----------------------------|
| Duplicate event in same/other file (~1.5%) | dedup on `event_id`, first-delivered copy wins |
| Duplicate file, same name re-delivered | skipped by load metadata / file registry |
| Same content re-delivered under a new file name | rows load, dedup on `event_id` |
| Late file (delivered 1-20 days after emission) | processed; history recomputed |
| Out-of-order events within and across files | state ordered by `(occurred_at, entity_version)` |
| Invalid JSON line (truncated) | quarantined as `INVALID_JSON`, rest of file loads |
| Contract violation (e.g. negative quantity, unknown currency) | quarantined as `CONTRACT_VIOLATION` |
| Historical correction (`supersedes_event_id`) | superseded event excluded, history recomputed |
| Schema additions (v2 fields, new CSV column) | absorbed without failure, reported by drift check |
| Missing FX files on weekends | forward-fill last known rate |
| FX restatement | latest `published_at` wins |

## 3. Snowflake physical design

One database per environment: `SRP_DEV`, `SRP_TEST` (`SRP_PROD` is documented, not
deployed). Object names are upper case in Snowflake and lower case in DuckDB.

| Schema | Purpose | Written by | Managed access |
|--------|---------|------------|----------------|
| `RAW` | lossless landing tables, stages, file formats, pipes | ingestion tasks / Snowpipe | yes |
| `CLEAN` | deduplicated, validated event tables (CDC output) | CDC tasks | yes |
| `QUARANTINE` | rejected records with error codes | CDC tasks | yes |
| `OPS` | audit, batch tracking, file registry, procedures, tasks, streams | ingestion + dbt hooks | yes |
| `STAGING` | dbt staging views | dbt | yes |
| `INTERMEDIATE` | dbt intermediate models | dbt | yes |
| `CORE` | dimensions and facts | dbt | yes |
| `MARTS` | analytics marts | dbt | yes |
| `MONITORING` | dbt data quality models (`dq_*`) | dbt | yes |
| `SECURITY` | masking / row access policies, mapping tables | security admin | yes |

### 3.1 RAW tables

`RAW.BILLING_EVENTS` and `RAW.PRODUCT_USAGE_EVENTS` (same structure):

| Column | Type | Source |
|--------|------|--------|
| `RAW_LINE` | VARCHAR | the original line, always populated |
| `_SOURCE_FILE` | VARCHAR | `METADATA$FILENAME` |
| `_SOURCE_FILE_ROW_NUMBER` | NUMBER | `METADATA$FILE_ROW_NUMBER` |
| `_SOURCE_FILE_CONTENT_KEY` | VARCHAR | `METADATA$FILE_CONTENT_KEY` |
| `_SOURCE_FILE_LAST_MODIFIED` | TIMESTAMP_TZ | `METADATA$FILE_LAST_MODIFIED` |
| `_LOAD_BATCH_ID` | VARCHAR | batch id of the load run |
| `_INGESTED_AT` | TIMESTAMP_TZ | load timestamp |

JSON lines are loaded as text with a CSV file format (`FIELD_DELIMITER = NONE`,
`ESCAPE_UNENCLOSED_FIELD = NONE`, `FIELD_OPTIONALLY_ENCLOSED_BY = NONE`), because
`TRY_PARSE_JSON` is not in the list of functions supported by COPY transformations and
`PARSE_JSON` would reject whole lines. RAW therefore never loses an invalid line; parsing
into VARIANT (`TRY_PARSE_JSON`) happens in the CDC step. `RAW_LINE` is the system of record.

`RAW.CRM_ACCOUNTS`: all CSV columns as VARCHAR (loaded with `MATCH_BY_COLUMN_NAME` and
`PARSE_HEADER = TRUE`; new header columns are added as VARCHAR by the load procedure and logged
in `OPS.SCHEMA_EVOLUTION_LOG`, because table-level schema evolution does not apply to COPY run
by a task; MATCH_BY_COLUMN_NAME forbids COPY transformations, so file metadata is captured with
the `INCLUDE_METADATA` copy option) +
`_SOURCE_FILE`, `_SOURCE_FILE_ROW_NUMBER`, `_INGESTED_AT` (and `_LOAD_BATCH_ID` where the
load mechanism allows it).

`RAW.FX_RATES`: `RATE_DATE`, `CURRENCY`, `RATE_TO_USD`, `PUBLISHED_AT` as VARCHAR + the same
metadata columns.

### 3.2 CLEAN tables (CDC output)

`CLEAN.BILLING_EVENTS`: one row per `event_id`.
`EVENT_ID`, `EVENT_TYPE`, `SCHEMA_VERSION`, `OCCURRED_AT` (TIMESTAMP_TZ), `EMITTED_AT`,
`ENTITY_TYPE`, `ENTITY_ID`, `ENTITY_VERSION`, `SUPERSEDES_EVENT_ID`, `PAYLOAD` (VARIANT, the
full envelope), `PAYLOAD_HASH` (SHA2 of `RAW_LINE`),
`_SOURCE_FILE`, `_SOURCE_FILE_ROW_NUMBER`, `_INGESTED_AT`, `_CDC_BATCH_ID`,
`_CDC_PROCESSED_AT`.

`CLEAN.PRODUCT_USAGE_EVENTS`: `EVENT_ID`, `EVENT_NAME`, `OCCURRED_AT`, `RECEIVED_AT`,
`CUSTOMER_ID`, `USER_ID`, `PAYLOAD`, `PAYLOAD_HASH` (needed for rule 5), `_SOURCE_FILE`,
`_INGESTED_AT`, `_CDC_BATCH_ID`,
`_CDC_PROCESSED_AT`.

CDC rules (identical in Snowflake and the local simulation):
1. Read new RAW rows (Snowflake: append-only stream; local: offset table over a
   simulation-only `_RAW_SEQ` column on the two event RAW tables).
2. Parse with `TRY_PARSE_JSON(RAW_LINE)`; NULL results -> `QUARANTINE.<SOURCE>_REJECTED`
   with `ERROR_CODE = 'INVALID_JSON'`.
3. Contract validation -> failures quarantined with `ERROR_CODE = 'CONTRACT_VIOLATION'` and an
   `ERROR_DETAIL` naming the first failed rule. The rule set below is the CDC gate; it covers
   every field the models depend on and must stay at least as strict as the JSON Schemas in
   `contracts/` for those fields. Snowflake SQL and the local simulation implement the same
   list; a parity test mutates one field per rule and requires both the JSON Schema and the
   local gate to reject it. "int" means an integer JSON number (`4900.0` is rejected).

   | Scope | Rules |
   |-------|-------|
   | envelope | `event_id`, `entity_id` non-empty strings; `event_type` in the 15 known types; `entity_type` matches the type table in 2.1; `occurred_at`, `emitted_at` ISO-8601 UTC; `entity_version` int >= 1; `schema_version` in (1, 2); key `supersedes_event_id` present (null or string); `data.object` is an object |
   | price | `price_id`, `plan_code` in the plan table; `billing_interval` in (month, year); `currency` in (USD, EUR, GBP); `unit_amount` int >= 0; `active` boolean |
   | customer | `customer_id`; `currency` in (USD, EUR, GBP); `created_at` ISO-8601 |
   | subscription | `subscription_id`, `customer_id`; `status` in (trialing, active, past_due, canceled); `currency` in (USD, EUR, GBP); `items` non-empty array; every item: `price_id`, `billing_interval` in (month, year) and equal across items, `unit_amount` int >= 0, `quantity` int >= 1; `discount` null or {`percent_off` int 1..100, `duration` in (forever, repeating), `start` ISO-8601, `end` null or ISO-8601 > `start`}; `cancellation_reason` null or in (customer_request, payment_failed, trial_expired); `current_period_start` < `current_period_end` |
   | invoice | `invoice_id`, `customer_id`; `currency` in (USD, EUR, GBP); `status` in (open, paid, void, uncollectible); `lines` array; every line: `amount` int, `discount_amount` int >= 0, `period_start` <= `period_end`; `total`, `amount_paid` int, `amount_paid` >= 0 |
   | payment | `payment_id`, `invoice_id`; `amount` int > 0; `currency` in (USD, EUR, GBP); `status` in (succeeded, failed); `attempt_number` int 1..4 |
   | refund | `refund_id`, `payment_id`; `amount` int > 0; `currency` in (USD, EUR, GBP) |
   | usage event | `event_id`, `customer_id` non-empty; `event_name` in the list of 2.2; `occurred_at` ISO-8601; `user_id` non-empty; `received_at` ISO-8601; `properties.duration_ms` absent or int >= 0 |
   | parsed by staging | price `plan_tier` int, `created_at`; subscription `start_date`, `created_at` ISO-8601, `trial_start`, `trial_end`, `canceled_at`, `ended_at` null or ISO-8601, `cancel_at_period_end` boolean, discount `duration_in_months` null or int; invoice `subtotal`, `discount_total`, `amount_remaining`, `attempt_count` int, `invoice_date`, `due_date`, `period_start`, `period_end` ISO-8601, `next_payment_attempt` null or ISO-8601, every line `line_id`, `line_type` in (subscription, proration), `quantity` int >= 1; payment `attempted_at`, refund `refunded_at` ISO-8601 |

   A record that is wrong but passes the gate (for example a valid but incorrect price) is
   corrected by the provider with a superseding event, or retracted by an operator with
   `OPS.SP_RETRACT_EVENT`, which moves the CLEAN row to quarantine (`RETRACTED`) and logs it
   in `OPS.EVENT_RETRACTIONS` so downstream incremental models reprocess its dates (locally:
   `srp retract-event`). The `RETRACTED` record is inserted already resolved
   (`RESOLUTION = 'DISMISSED'`); later copies of a retracted `event_id` are quarantined as
   `RETRACTED` instead of being inserted again.
4. Within the batch keep the first copy per `event_id` ordered by
   `(_INGESTED_AT, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)`.
5. `MERGE` into CLEAN on `EVENT_ID`: insert when not matched; never update. If matched and
   the payload hash differs, write `ERROR_CODE = 'PAYLOAD_CONFLICT'` to quarantine.
   Every copy is compared with one reference copy: the CLEAN copy if the `event_id` is
   already in CLEAN, otherwise the kept first copy of the batch; a copy whose hash differs is
   quarantined the same way, so the result does not depend on how rows are batched.
6. Steps 1-5 plus an `OPS.CDC_RUNS` audit row commit in one transaction. A failure rolls back
   everything, including the stream offset, so a retry reprocesses the same rows.

RAW row identity is `(_LOAD_BATCH_ID, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)`; CLEAN and
QUARANTINE carry all three columns. Accounting invariant (tested): every RAW row is exactly
one of inserted into CLEAN, duplicate of an `event_id` already in CLEAN, or quarantined, keyed
by the full RAW row identity. Quarantine inserts are idempotent per RAW row identity and error
code (reprocessing the same RAW row after stream recovery does not duplicate them); reloading a
file with `FORCE` creates new RAW rows and therefore new quarantine records, which monitoring
counts by distinct `(_SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, SHA2(RAW_LINE))`. A replay inserts
the corrected line into RAW with `_LOAD_BATCH_ID = 'replay-<id>'`, the original file and row
number, and `_REPLAY_OF_QUARANTINE_ID`; the original quarantine record is kept with
`RESOLUTION = 'REPLAYED'`.

`QUARANTINE.BILLING_EVENTS_REJECTED` / `QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED`:
`QUARANTINE_ID` (SHA2 of `_LOAD_BATCH_ID|_SOURCE_FILE|_SOURCE_FILE_ROW_NUMBER|ERROR_CODE`,
the idempotency key), `RAW_LINE`, `ERROR_CODE` (`INVALID_JSON`, `CONTRACT_VIOLATION`,
`PAYLOAD_CONFLICT`, `RETRACTED`), `ERROR_DETAIL`, `EVENT_ID` (nullable), `_SOURCE_FILE`,
`_SOURCE_FILE_ROW_NUMBER`, `_LOAD_BATCH_ID`, `_CDC_BATCH_ID`, `QUARANTINED_AT`,
`RESOLVED_AT` (nullable), `RESOLUTION` (nullable: `REPLAYED`, `DISMISSED`).
RAW event tables additionally carry nullable `_REPLAY_OF_QUARANTINE_ID`; CLEAN tables carry
`_LOAD_BATCH_ID`.

### 3.3 OPS tables
- `OPS.INGESTION_BATCHES`: `BATCH_ID`, `SOURCE`, `STARTED_AT`, `FINISHED_AT`, `STATUS`
  (`RUNNING`|`SUCCEEDED`|`FAILED`|`PARTIAL`), `FILES_SEEN`, `FILES_LOADED`, `FILES_SKIPPED`,
  `FILES_FAILED`, `ROWS_LOADED`, `ERROR_CLASS`, `ERROR_MESSAGE`.
- `OPS.FILE_LOAD_AUDIT`: one row per file per batch: `BATCH_ID`, `SOURCE`, `FILE_NAME`,
  `FILE_CONTENT_KEY`, `STATUS` (`LOADED`|`SKIPPED_ALREADY_LOADED`|`LOAD_FAILED`),
  `ROWS_PARSED`, `ROWS_LOADED`, `FIRST_ERROR`, `LOGGED_AT`.
- `OPS.CDC_RUNS`: `CDC_BATCH_ID`, `SOURCE`, `STARTED_AT`, `FINISHED_AT`, `ROWS_READ`,
  `ROWS_INSERTED`, `ROWS_DUPLICATE`, `ROWS_QUARANTINED`, `STATUS`.
- `OPS.DBT_RUN_RESULTS`: written by a dbt `on-run-end` hook.

Error classes for pipeline failures: `SOURCE_MISSING`, `LOAD_FAILED`, `CDC_FAILED`,
`TRANSFORM_FAILED`, `DQ_FAILED`, `DEPLOY_FAILED`.

### 3.4 Warehouses (per environment, prefix `SRP_<ENV>_`)

| Warehouse | Size | Auto-suspend | Used by |
|-----------|------|--------------|---------|
| `SRP_<ENV>_INGEST_WH` | XSMALL | 60 s | COPY and CDC tasks |
| `SRP_<ENV>_TRANSFORM_WH` | XSMALL | 60 s | dbt |
| `SRP_<ENV>_ANALYTICS_WH` | XSMALL | 60 s | analysts, Streamlit |

All: `AUTO_RESUME = TRUE`, `INITIALLY_SUSPENDED = TRUE`, single cluster, query timeout 1800 s
(transform/ingest) and 600 s (analytics). Benchmark warehouses are created and dropped by the
performance scripts only, with explicit approval. Tasks use `SRP_<ENV>_INGEST_WH` (not
serverless) so that resource monitors cap their spend; Snowpipe is serverless and is covered
by budget monitoring instead (resource monitors do not apply to serverless features).

Resource monitor `SRP_<ENV>_RM` on all three warehouses: monthly quota (dev 20, test 10
credits), notify at 75% and 90%, suspend at 100%, suspend immediately at 110%. Snowflake lets
only `ACCOUNTADMIN` create resource monitors and assign warehouses to them, so Terraform applies
these through a separate, interactively authenticated administrator provider alias.

### 3.5 Roles

Account-level functional roles (per environment):

| Role | Purpose | Granted to |
|------|---------|------------|
| `SRP_<ENV>_OWNER` | owns the database, schemas, warehouses and the objects deployed by `snowflake/migrations`; inherits the workload roles below (dbt models are owned by `TRANSFORMER`) | `SYSADMIN`, `SRP_PROVISIONER` |
| `SRP_<ENV>_INGEST` | runs COPY, Snowpipe, streams, CDC; owns the ingestion tasks | `SRP_<ENV>_OWNER` (dev: also `SRP_<ENV>_ENGINEER`) |
| `SRP_<ENV>_TRANSFORMER` | dbt service role | `SRP_<ENV>_TRANSFORM_SVC` user, `SRP_<ENV>_OWNER` |
| `SRP_<ENV>_ENGINEER` | human developer: read all layers, operate pipelines in dev | engineers |
| `SRP_<ENV>_ANALYST` | read-only marts | analysts, `SRP_<ENV>_ENGINEER` |
| `SRP_<ENV>_PII_READER` | sees unmasked PII (Enterprise edition only) | explicitly assigned users |

Platform-level roles: `SRP_PROVISIONER` (privileged administrator role used interactively by
named administrators to run Terraform; created once by bootstrap SQL run by an administrator;
granted to `SECURITYADMIN` because it holds `MANAGE GRANTS`; no service user) and
`SRP_SECURITY_ADMIN` (policies, optional).

Access roles are **database roles** inside each environment database:

| Database role | Privileges |
|---------------|-----------|
| `RAW_RW` | RAW, CLEAN, QUARANTINE, OPS: usage, select; select on OPS streams; usage on the five routine load, CDC and finalizer procedures, granted one by one in the migrations, never on the operator procedures `SP_REPLAY_QUARANTINE` and `SP_RETRACT_EVENT`; monitor/operate OPS tasks and RAW pipes; create task in OPS. No DML or truncate: writes happen only inside owner's rights procedures |
| `RAW_R` | RAW, CLEAN, QUARANTINE, OPS: usage, select; monitor tasks and pipes |
| `ANALYTICS_RW` | STAGING, INTERMEDIATE, CORE, MARTS, MONITORING: usage, create table/view/dynamic table, select, DML; insert on `OPS.DBT_RUN_RESULTS` |
| `ANALYTICS_R` | STAGING, INTERMEDIATE, CORE, MARTS, MONITORING: usage, select |
| `MARTS_R` | CORE, MARTS: usage, select |

Mapping: `INGEST` <- `RAW_RW`; `TRANSFORMER` <- `RAW_R` + `ANALYTICS_RW`; `ENGINEER` <-
`RAW_R` + `ANALYTICS_R`; `ANALYST` <- `MARTS_R`. Future grants are defined for every schema
that a functional role reads (all except `SECURITY`). Routine workloads never use
`ACCOUNTADMIN`. Full matrix: [security-rbac.md](security-rbac.md).

Service user: `SRP_<ENV>_TRANSFORM_SVC` (`TYPE = SERVICE`, key-pair authentication, default
role `SRP_<ENV>_TRANSFORMER`, default warehouse `SRP_<ENV>_TRANSFORM_WH`). Optional CI user
`SRP_<ENV>_CI_SVC` (`TYPE = SERVICE`, GitHub Actions OIDC workload identity federation).

### 3.6 External storage
- GCS bucket `<project>-srp-<env>-landing` (uniform bucket-level access, versioning on,
  lifecycle delete after 90 days, no public access).
- Storage integration `SRP_<ENV>_GCS_INT` limited to `gcs://<bucket>/landing/`.
- External stage `RAW.LANDING_STAGE` -> `gcs://<bucket>/landing/`.
- Notification integration `SRP_<ENV>_GCS_NOTIFY_INT` (Pub/Sub) used only by the usage
  Snowpipe. Terraform creates the topic `srp-<env>-usage-landing` (bucket notification,
  `OBJECT_FINALIZE`, prefix `landing/product/usage/`) and the pull subscription
  `srp-<env>-usage-snowpipe`; the integration itself is created in SQL.
- Local development replaces GCS with `data/landing/`.

### 3.7 Ingestion mechanisms
| Source | Mechanism | Schedule | Rationale |
|--------|-----------|----------|-----------|
| billing events | task graph: COPY INTO -> CDC procedure | hourly | low volume, batch is cheaper and auditable |
| product usage | Snowpipe auto-ingest -> stream -> triggered task CDC | continuous | many small files, low latency |
| CRM accounts | COPY INTO in daily task graph | daily | small reference data |
| FX rates | COPY INTO in daily task graph | daily | small reference data |

Bulk COPY uses `ON_ERROR = ABORT_STATEMENT` per batch of files and, when that fails on a data
error, retries file by file so that a corrupt file is audited as `LOAD_FAILED` without blocking
other files (`ON_ERROR` is documented as unreliable for CSV loads into tables with streams). The
optional Snowpipe keeps its default `SKIP_FILE` and is monitored for partial loads. Because JSON
is loaded as text, invalid JSON lines do not fail the file and are quarantined by CDC instead.

## 4. Transformation design (dbt)

dbt project in `dbt/` (project name `srp`, profile `srp`). Targets: `local` (DuckDB file
`data/local/warehouse.duckdb`), `dev` and `test` (Snowflake, key-pair auth from environment
variables), `ci` (Snowflake test database, GitHub Actions OIDC workload identity). The same
models run on both adapters; adapter differences live only in macros
under `dbt/macros/cross_db/` using `adapter.dispatch`.

Sources: `clean.billing_events`, `clean.product_usage_events`, `raw.crm_accounts`,
`raw.fx_rates`. Seeds (schema `STAGING`): `fx_planning_rates` (USD 1.000000, EUR 1.080000,
GBP 1.270000); `schema_expected_keys` (schema `MONITORING`, schema_version 1 key baseline for
drift detection).

Models (`stg_` = view, `int_` = view or table, `dim_`/`fct_` = table or incremental,
`mart_` = table):

| Model | Grain |
|-------|-------|
| `stg_billing__events` | event (adds `is_superseded`) |
| `stg_billing__prices` | price (latest snapshot) |
| `stg_billing__customers` | customer event |
| `stg_billing__subscription_events` | subscription event (non-superseded) |
| `stg_billing__subscription_items` | subscription event x item (FLATTEN) |
| `stg_billing__invoices` | invoice event |
| `stg_billing__invoice_lines` | latest invoice snapshot x line (FLATTEN) |
| `stg_billing__payments` | payment attempt |
| `stg_billing__refunds` | refund |
| `stg_crm__accounts` | CRM account version |
| `stg_fx__rates` | currency x rate_date (latest published) |
| `stg_product__usage_events` | usage event |
| `int_fx_daily_rates` | currency x calendar day (forward filled, USD = 1) |
| `int_subscription_versions` | subscription version (effective events; feeds `dim_subscription`) |
| `int_subscription_version_items` | subscription version x item (with planning rate) |
| `int_subscription_month_end_states` | subscription x month (state and MRR at month end) |
| `dim_date` | day |
| `dim_customer` | customer version (SCD2 from CRM history + billing attributes) |
| `dim_plan` | price |
| `dim_subscription` | subscription version (SCD2 over effective state) |
| `fct_subscription_events` | effective subscription event with change classification |
| `fct_daily_subscription_snapshot` | subscription x day (incremental) |
| `fct_invoices` | invoice (latest state) |
| `fct_invoice_lines` | invoice line |
| `fct_payments` | payment attempt |
| `fct_refunds` | refund |
| `fct_daily_account_usage` | customer x day |
| `int_customer_month_end_mrr` | customer x month |
| `int_mrr_movements` | customer x month |
| `mart_mrr_monthly` | month |
| `mart_mrr_movements` | customer x month |
| `mart_customer_retention` | cohort month x months since cohort |
| `mart_revenue_summary_monthly` | month |
| `mart_payment_health_monthly` | month |
| `mart_account_health` | customer (current) |
| `mart_dunning_queue` | invoice currently in dunning (Snowflake dynamic table, `TARGET_LAG = '1 hour'` in production via var `dunning_queue_target_lag`; dev/test omit it, so the table has `SCHEDULER = DISABLE` and each dbt run refreshes it; table on DuckDB; no contract) |
| `dq_*` (schema `MONITORING`) | volume anomaly, duplicate rates, schema drift, quarantine summary, cash reconciliation |

`dim_customer` is built from retained CRM history rather than dbt snapshots so that history
is reproducible from RAW. Facts carry both natural keys and point-in-time surrogate keys.

### 4.1 Incremental strategy for the daily snapshot
`fct_daily_subscription_snapshot` is range-replaced (custom strategy `range_replace`): the
recomputed days are built into a temporary table, then one transaction deletes every stored
day `>= reprocess_from` and inserts them, so a day whose rows all disappeared is removed as in
a full refresh (`delete+insert` on the keys of the new rows would keep it) and a failed run
leaves the previous rows in place. Each run recomputes **all subscriptions** for every day
`>= reprocess_from` where
`reprocess_from = min(` earliest `occurred_at` date of subscription events with
`_cdc_processed_at` greater than the max `_cdc_processed_at` already reflected in the
table`, the earliest stored day whose `customer_key` differs from the current point-in-time
lookup in `dim_customer`, the day after the last stored date_day, as_of_date - lookback_days)`; `lookback_days`
defaults to 3. This makes late-arriving
events and corrections of any age produce the same result as a full refresh. The model stores
`source_watermark` (max `_cdc_processed_at` seen). This is safe because CLEAN is written by a
single serialized task, so committed `_cdc_processed_at` values are monotonic. CRM versions
change customer attributes on past days, so they are a second change source with their own
watermark column (`crm_watermark`, max `_ingested_at`); watermarks of different writers are
never compared with each other. Customer events (billing CDC clock) and
`OPS.EVENT_RETRACTIONS` (date `occurred_at`, clock `retracted_at`, column
`retraction_watermark`) are further change sources. Rows are re-read from
`watermark_safety_minutes` before each stored watermark (default 60 on Snowflake, where a
commit can become visible after a later timestamp was read; 0 locally).
`fct_daily_account_usage` uses the same mechanism; its customer keys also depend on billing
events, so it tracks retractions of both CDC sources with separate watermarks
(`retraction_watermark` for usage, `billing_retraction_watermark` for billing).

`as_of_date` (dbt var, default: max `occurred_at` date of CLEAN billing rows committed before
the dbt invocation started) bounds the snapshot and every fact so runs are deterministic;
one macro defines it for all models.

## 5. Metric definitions

All MRR values are in USD at **constant currency**: local amount x `fx_planning_rates` rate.
Cash, invoiced and recognized amounts use the **spot** rate of the transaction date from
`int_fx_daily_rates`.

### 5.1 Subscription MRR at a point in time
State of a subscription at the end of UTC day `d` = the non-superseded event with the
greatest `(occurred_at, entity_version)` where `occurred_at < d + 1 day`.

```
interval_months = 1 for month, 12 for year
t_d             = d + 1 day (midnight UTC that ends day d)
discount_pct    = percent_off if discount.start < t_d and (discount.end is null or discount.end >= t_d) else 0
item_mrr_local  = round(unit_amount * quantity * (100 - discount_pct) / 100 / interval_months / 100, 6)
item_mrr_usd    = round(item_mrr_local * planning_rate_to_usd, 6)
subscription_mrr_usd = sum(item_mrr_usd) if status in ('active', 'past_due') else 0
```
- The discount interval is half-open `[start, end)`; evaluating at the end of day `d` means
  it applies on day `d` when it was active just before `t_d`. Example: `WELCOME20` with
  start 2024-03-01 and end 2024-06-01 discounts the March, April and May month ends.
- `trialing` and `canceled` contribute 0. `past_due` stays in MRR until the subscription is
  canceled (involuntary churn).
- All arithmetic is decimal (Snowflake NUMBER, DuckDB DECIMAL(38,12) intermediate), never
  floating point. Rounding is half away from zero.

### 5.2 Customer month-end MRR and movements
`customer_mrr(m)` = sum of `subscription_mrr_usd` at the last day of month `m` over all the
customer's subscriptions. With `prev = customer_mrr(m-1)` and `curr = customer_mrr(m)`:

| Movement | Condition | Amount |
|----------|-----------|--------|
| new | `prev = 0`, `curr > 0`, customer never had MRR > 0 at an earlier month end | `curr` |
| reactivation | `prev = 0`, `curr > 0`, customer had MRR > 0 at an earlier month end | `curr` |
| expansion | `prev > 0`, `curr > prev` | `curr - prev` |
| contraction | `prev > 0`, `0 < curr < prev` | `prev - curr` |
| churn | `prev > 0`, `curr = 0` | `prev` |

Identity (must hold exactly for every month):
`closing = opening + new + reactivation + expansion - contraction - churn`, and
`opening(m) = closing(m-1)`. Movements are measured at customer level so moving between
subscriptions or plans is not churn. Starts and churns within one month that do not span a
month end are not visible (documented limitation of month-end snapshots).

Churn is split into `voluntary` and `involuntary` (all of the customer's subscriptions that
were active at the previous month end ended with `cancellation_reason = 'payment_failed'`).

### 5.3 Rates and retention
- `arr = mrr x 12`.
- Logo churn rate(m) = churned customers / opening customers.
- Monthly GRR(m) = (opening - churn - contraction) / opening.
- Monthly NRR(m) = (opening - churn - contraction + expansion) / opening. Reactivation is
  excluded because reactivated customers are not in the opening base.
- Trailing-12-month NRR(m) = sum over customers with `customer_mrr(m-12) > 0` of
  `customer_mrr(m)` / sum of their `customer_mrr(m-12)`.
- Trailing-12-month GRR(m) = same base, numerator `sum(min(customer_mrr(m), customer_mrr(m-12)))`.
- Cohort: month of the first month end with `customer_mrr > 0`. For `k` months since
  cohort: logo retention = customers with `customer_mrr > 0` / cohort size; net revenue
  retention = cohort `sum(customer_mrr)` / cohort starting MRR.

### 5.4 Cash, invoicing, refunds and recognition (USD at spot rate)
- Invoiced amount(m) = sum of `total` of invoices finalized in `m`, excluding `void`.
- Collected cash(m) = sum of `amount` of `succeeded` payments attempted in `m`.
- Refunds(m) = sum of refunds with `refunded_at` in `m`. Net cash = collected - refunds.
- Refund rate(m) = refunds(m) / collected cash(m).
- Payment failure rate(m) = failed attempts / all attempts in `m`.
- First-attempt failure rate(m) = invoices whose attempt 1 in `m` failed / invoices with an
  attempt 1 in `m`.
- Dunning recovery rate(m) = of invoices whose first attempt failed in `m`, the share
  eventually paid.
- Recognized revenue (simplified, **not** ASC 606 / IFRS 15 compliant): each line of a
  non-void, non-uncollectible invoice is recognized straight-line per day over
  `[period_start, min(period_end, service_end))` at the invoice-date spot rate, where
  `service_end` is the subscription's final cancellation (`ended_at`) if it happened by
  `as_of_date`. The unserved remainder of a cut-short invoice minus its
  `subscription_canceled` refunds is recognized in the cancellation month. Proration lines
  are recognized over their own period.

## 6. Simulation rules (generator)
- Time window default `2024-01-01` to `2025-12-31` (UTC). `as_of` = window end.
- New customers arrive daily (Poisson-like, deterministic RNG). 40% start a 14-day trial; 60%
  of trials convert (subscription becomes `active` at `trial_end`), the rest end with
  `status = canceled`, `cancellation_reason = trial_expired` (no MRR, not churn).
- 70% monthly / 30% annual (enterprise always annual).
- Upgrades (plan tier up or seats up) are effective immediately with proration lines;
  downgrades (tier down or seats down) take effect at `current_period_end`.
- Voluntary cancellation: 80% at period end (`cancel_at_period_end = true`, then
  `subscription.canceled` at period end), 20% immediate with a prorated
  `subscription_canceled` refund for annual plans.
- Failed payments: ~8% of first attempts fail; retries 3, 5 and 7 days after the first
  attempt; status
  `past_due` during dunning; success -> `active`; all 4 attempts fail -> invoice
  `uncollectible` and subscription `canceled` with `payment_failed`.
- Partial refunds: ~2% of succeeded payments get a 10-50% `service_issue` refund.
- Reactivation: ~25% of churned customers start a new subscription 1-6 months later.
- Discounts: ~20% of new subscriptions get `WELCOME20` (20%, repeating 3 months) or
  `PARTNER10` (10%, forever). `WELCOME20` is offered on monthly subscriptions only, so a
  single annual invoice never carries a 3-month discount; the discount starts with the first
  paid period.
- Segment changes in CRM for ~10% of accounts during the window.
- Deterministic: the same seed and config produce byte-identical files.

Volume profiles: `tiny` (25 customers, for unit tests), `small` (300, local default),
`medium` (3,000), `large` (30,000; Snowflake benchmarks only).

## 7. Golden scenarios

`tests/golden/` contains hand-authored event files for a handful of named customers, each
exercising one behaviour (monthly new, annual normalization, mid-cycle upgrade, scheduled
downgrade, cancellation at period end, immediate cancellation with partial refund, failed
payment recovered, involuntary churn, reactivation, discount expiry, duplicate + late +
corrected event). `tests/golden/expected_*.csv` contain results calculated by hand, with
the arithmetic documented in `tests/golden/README.md`. They are the independent oracle for
the transformation logic.

## 8. Local simulation boundary

`srp` CLI commands run locally without credentials. The local loader and CDC step in
`src/srp/local/` reproduce the documented Snowflake semantics (file registry instead of
COPY load metadata, offset table instead of streams, one DuckDB transaction instead of a
Snowflake transaction). They are a simulation for development and testing and are labelled
as such in all output. Snowflake-only behaviour (Snowpipe, tasks, Time Travel, cloning,
RBAC, policies) is implemented in `snowflake/` and `terraform/` and verified only when
executed against a real account.

## 9. Ground truth output (`data/truth/`)
Written by the generator from its internal simulation state (independent of event
processing):
- `customer_month_end_mrr.csv`: `customer_id,month,mrr_usd` (all customer-months from first
  activity to window end, including zeros after churn). In all truth files `month` is the
  first day of the month (`YYYY-MM-01`); MRR has 6 decimals, cash amounts are exact (8
  decimals); the last month is evaluated at the window end if the window ends mid-month.
- `monthly_cash.csv`: `month,invoiced_usd,collected_usd,refunds_usd` at spot rates.
- `payment_attempts_monthly.csv`: `month,attempts,failed_attempts`.
- `anomalies.csv`: every injected anomaly with `anomaly_type,file,event_id,expected_handling`.
- `scenario_catalog.csv`: `customer_id,scenario` tags for test selection.
