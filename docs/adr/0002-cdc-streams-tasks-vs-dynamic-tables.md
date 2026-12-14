# ADR 0002: Streams and tasks for RAW to CLEAN CDC; dynamic table only for the dunning queue

Status: Accepted

## Context
RAW event tables are append-only and receive duplicates, invalid lines and late files.
CLEAN must contain each `event_id` once, with invalid records quarantined. Options:
1. Stream + task running an idempotent MERGE.
2. Dynamic table defined as "dedup RAW".
3. dbt incremental model reading RAW with a `_INGESTED_AT` high-watermark.

## Decision
Option 1 for `RAW -> CLEAN`, for both event sources.

- A stream offset only advances when the consuming DML commits (docs: streams intro), so
  the CDC procedure buffers the stream, quarantines, merges and audits in one transaction.
  A failure rolls everything back and the retry sees the same rows.
- A timestamp watermark (option 3) can skip rows: a COPY that started earlier may commit
  later with an older `_INGESTED_AT` than rows already processed. Stream offsets are based
  on table versions, not timestamps, so they do not have this race.
- Quarantine needs to write to a second table from the same change set, which a dynamic
  table (single SELECT) cannot do, and dynamic tables cannot express "insert-only, never
  update a CLEAN row".
- Because CLEAN is written by one serialized task, `_CDC_PROCESSED_AT` is monotonic for
  committed rows; downstream dbt incremental models can safely use it as a watermark.

A dynamic table is used once, for `mart_dunning_queue`: an operational list for the
collections team where freshness (target lag 1 hour, independent of the dbt schedule)
matters more than a batch quality gate, and no financial reporting depends on it.

## Consequences
- Staleness: an unconsumed stream becomes stale after the table retention, extended up to
  `MAX_DATA_EXTENSION_TIME_IN_DAYS` (default 14). Monitoring alerts on `STALE_AFTER`, and
  recovery recreates the stream and reprocesses RAW; the insert-only MERGE makes that
  idempotent (runbook: docs/runbooks/stale-stream.md).
- The guarantee is effectively-once **effect** in CLEAN per `event_id`, not end-to-end
  exactly-once delivery (docs/ingestion-and-cdc.md).
