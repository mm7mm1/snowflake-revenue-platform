# Local development (DuckDB simulation)

Everything on this page runs without Snowflake or Google Cloud credentials. The local path
simulates the Snowflake ingestion layer on DuckDB and runs the same dbt project on
dbt-duckdb (spec section 8, ADR 0009). Every `srp` command below prints a banner saying it is
a local simulation; nothing here is evidence that the Snowflake objects in `snowflake/` work.

## Quick start

```bash
uv sync --extra local --extra app
uv run srp run-local --profile small --seed 42
```

`run-local` generates `data/landing/` and `data/truth/` if the manifest is missing, loads RAW,
runs CDC, runs `dbt build --target local --project-dir dbt --profiles-dir dbt` with
`SRP_DUCKDB_PATH` pointing at the warehouse file (default `data/local/warehouse.duckdb`) and
finally compares the marts with the ground truth. Exit code 0 means every check passed.
When it generates data (missing manifest or `--regenerate`) it also deletes the existing
warehouse file, so two datasets are never mixed. A re-run on the same landing zone is
idempotent: every file is skipped by the registry and CDC finds no new rows.

Individual steps:

| Command | What it does |
|---------|--------------|
| `srp load-local [--until TS] [--force] [--source billing\|usage\|crm\|fx] [--allow-partial]` | COPY INTO simulation, one batch per source |
| `srp cdc-local [--source billing\|usage\|all] [--recover-stale]` | stream + task simulation RAW -> CLEAN/QUARANTINE |
| `srp replay-quarantine --source S --export F` / `--corrections F` | export unresolved rows, replay corrected lines |
| `srp retract-event --source billing\|usage --event-id ID --reason TEXT [--retracted-by WHO]` | withdraw an accepted event from CLEAN (spec 3.2 retraction) |
| `srp verify-local --truth data/truth` | marts vs generator ground truth (exit 1 + diff on mismatch) |
| `srp verify-golden --golden tests/golden` | marts vs hand-calculated expected CSVs |
| `srp reset-local` | delete the DuckDB file |

When individual files fail (file-level isolation, as the Snowflake per-file COPY fallback
provides) the other files still load, the files are
listed as `LOAD_FAILED` and the batch status in `ops.ingestion_batches` is `PARTIAL`;
`load-local` and `run-local` then exit 1 with the failed files (before dbt runs), so marts
are never published from an incomplete load by accident. `--allow-partial` accepts the gap
explicitly. A crash of a whole batch, a missing landing directory or a CDC failure exits 1.

Incremental arrival: `srp load-local --until 2024-06-30T23:59:59Z`, then `srp cdc-local` and
`dbt build`; repeat with later cut-offs. Fault injection for tests and demos:
`SRP_LOAD_FAIL_AFTER_FILES=<n>` (load batch fails after n files, before commit) and
`SRP_CDC_FAIL_AT=after_merge|after_quarantine|before_commit`.

Quarantine replay: `--export` writes one JSON object per unresolved row, keyed by
`quarantine_id`; edit `raw_line` (or set it to `null` to dismiss) and pass the file to
`--corrections`. Replayed lines are appended to RAW under batch `replay-<source>-<ts>Z`
with the original `_source_file` and row number and `_replay_of_quarantine_id`; the record
gets `RESOLUTION = 'REPLAYED'` (or `'DISMISSED'`), and CDC runs. Only unresolved records are
replayed, so repeating the command changes nothing.

Retraction: `srp retract-event` moves the CLEAN row to quarantine (`ERROR_CODE = 'RETRACTED'`,
resolved as `DISMISSED`) and writes `ops.event_retractions` in one transaction. Later copies
of the event are quarantined as `RETRACTED`; the next `dbt build` recomputes the daily facts
from the event's `occurred_at`. The local warehouse has no migrations: after pulling schema
changes run `srp reset-local`. A DuckDB file built by an older DDL is refused at startup
(`ops.local_schema_version`) instead of failing later inside dbt.

Tests: `uv run pytest tests -q -m "not e2e"` (unit) and `uv run pytest tests -q -m e2e`
(full pipeline on the `tiny` profile, needs the dbt project; slower).

## What is simulated and how it differs from Snowflake

| Semantic | Snowflake mechanism | Local equivalent | Known differences |
|----------|--------------------|------------------|-------------------|
| Lossless JSON landing | COPY with CSV format, `FIELD_DELIMITER = NONE`, text into `RAW_LINE` | file split on `\n` into `raw_line`, never parsed | blank lines are skipped (assumes `SKIP_BLANK_LINES = TRUE`); row numbers are physical line numbers |
| Load metadata | per-table load metadata (64 days), keyed by file and checksum; `FORCE = TRUE` | `ops.file_registry` keyed by (path, SHA-256 of content); `--force` | no 64-day expiry and no `LOAD_UNCERTAIN_FILES` case; Snowpipe (usage) dedups on path only and would skip changed content under the same name, the registry reloads it |
| File-level isolation | `ON_ERROR = SKIP_FILE` | invalid UTF-8, CSV field-count mismatch, unexpected FX header or a manifest file missing on disk -> `LOAD_FAILED` for that file, batch `PARTIAL` | failed files are not registered and are retried on every run; how bulk COPY treats a previously failed, unchanged file is not verified against an account |
| Metadata columns | `METADATA$FILENAME`, `FILE_ROW_NUMBER`, `FILE_CONTENT_KEY`, `FILE_LAST_MODIFIED` | manifest path, line number, SHA-256, manifest `delivered_at` | content key is SHA-256, not Snowflake's checksum format |
| Load time | `_INGESTED_AT` set by the COPY run | wall clock per file, forced strictly increasing in delivery order | files of one COPY statement can share `_INGESTED_AT` in Snowflake (a per-statement timestamp), so rule 4 ties fall back to file name there; duplicates are identical by contract, so only lineage columns can differ |
| Delivery order | object arrival / Pub/Sub notifications | `_manifests/deliveries.jsonl`, stable-sorted by `delivered_at`; `--until` cut-off | without a manifest the loader falls back to a sorted listing (no delivery time) |
| CRM schema evolution | load procedure: `INFER_SCHEMA` on the header, `ADD COLUMN IF NOT EXISTS ... VARCHAR`, then COPY with `MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE`, `INCLUDE_METADATA` (table-level schema evolution is not supported for COPY run by tasks) | unknown header columns added as VARCHAR and logged to `ops.schema_evolution_log` | empty CSV fields become NULL (`EMPTY_FIELD_AS_NULL`) |
| Load atomicity | one COPY statement per source | one DuckDB transaction per source batch; crash -> batch `FAILED`, nothing written | - |
| Stream offset | append-only stream on RAW | `ops.cdc_offsets.last_raw_seq` over the simulation-only `_raw_seq` column | `_raw_seq` exists only locally; safe because the loader is the single writer |
| CDC trigger | triggered/scheduled task with `WHEN SYSTEM$STREAM_HAS_DATA` | `srp cdc-local`; no RAW rows -> no run, no `ops.cdc_runs` row | no scheduling, no overlap policy, no task retries |
| Parse | `TRY_PARSE_JSON` | `json.loads` that rejects duplicate keys, NaN/Infinity and lone surrogates | other parser edge cases (number precision, very deep nesting) may differ |
| Contract checks, dedup, MERGE | procedure SQL (spec 3.2 rules 3-5) | same rules in `srp.local.contract` and a DuckDB `MERGE ... WHEN NOT MATCHED THEN INSERT` | every copy is compared with one reference: the CLEAN copy if there is one, else the first copy in the batch, so batching cannot change the result |
| CDC atomicity | one transaction including the stream offset | one DuckDB transaction including the offset; a `FAILED` run row is written after rollback | - |
| Stale stream | recreate stream (`SHOW_INITIAL_ROWS`), reprocess | `--recover-stale`: offset 0 in the same transaction; idempotent | a local offset never goes stale by itself; recovery is exercised on demand |
| Quarantine replay | INSERT corrected rows into RAW, CDC picks them up | `srp replay-quarantine` inserts the edited line | V012 replays the unchanged `RAW_LINE` and names batches `REPLAY-<uuid>`; aligning both is open |
| Time zone | session `TIMEZONE` | connections set `TimeZone = 'UTC'`; dbt profile does the same | - |

Not simulated at all: Snowpipe and Pub/Sub notifications, task graphs and schedules, Time
Travel, zero-copy cloning, RBAC and managed access, masking and row access policies, resource
monitors, warehouse sizing and query performance. Those live in `snowflake/` and `terraform/`
and stay unverified until executed against an account.
