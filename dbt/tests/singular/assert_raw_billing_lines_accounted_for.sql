-- Accounting invariant of the CDC step (spec 3.2), keyed by the full RAW row identity
-- (_load_batch_id, _source_file, _source_file_row_number): every RAW billing row processed
-- by CDC is exactly one of
--   * the CLEAN row it produced,
--   * one quarantine record (any error code, resolved or not: a replayed record stays as
--     the audit of the original row, and its corrected copy is a different RAW row with
--     batch 'replay-...'),
--   * a duplicate of an event_id that is in CLEAN, or of an event an operator retracted
--     (its copies that CDC saw before the retraction were counted as duplicates).
-- A FORCE reload creates new RAW rows with a new batch id, so each copy is judged on its
-- own. Rows ingested after the start of the last successful CDC run may still be waiting
-- for CDC and are not judged.
with raw_rows as (
    select
        raw_line,
        _load_batch_id,
        _source_file,
        _source_file_row_number
    from {{ source('raw', 'billing_events') }}
    where _ingested_at <= (
        select max(started_at)
        from {{ source('ops', 'cdc_runs') }}
        where source in ('billing', 'billing_events')
            and status = 'SUCCEEDED'
    )
),

clean_rows as (
    select _load_batch_id, _source_file, _source_file_row_number, event_id
    from {{ source('clean', 'billing_events') }}
),

quarantine_rows as (
    select _load_batch_id, _source_file, _source_file_row_number, count(*) as records
    from {{ source('quarantine', 'billing_events_rejected') }}
    group by _load_batch_id, _source_file, _source_file_row_number
),

known_events as (
    select event_id from clean_rows
    union
    select event_id
    from {{ source('ops', 'event_retractions') }}
    where source = 'billing_events'
),

classified as (
    select
        raw_rows._load_batch_id,
        raw_rows._source_file,
        raw_rows._source_file_row_number,
        clean_rows.event_id is not null as is_clean,
        coalesce(quarantine_rows.records, 0) as quarantine_records,
        {{ json_text(try_parse_json('raw_rows.raw_line'), 'event_id') }} as parsed_event_id
    from raw_rows
    left join clean_rows
        on raw_rows._load_batch_id = clean_rows._load_batch_id
        and raw_rows._source_file = clean_rows._source_file
        and raw_rows._source_file_row_number = clean_rows._source_file_row_number
    left join quarantine_rows
        on raw_rows._load_batch_id = quarantine_rows._load_batch_id
        and raw_rows._source_file = quarantine_rows._source_file
        and raw_rows._source_file_row_number = quarantine_rows._source_file_row_number
)

select classified.*
from classified
left join known_events
    on classified.parsed_event_id = known_events.event_id
where
    -- a row must not be both loaded and rejected, nor rejected twice
    (classified.is_clean and classified.quarantine_records > 0)
    or classified.quarantine_records > 1
    -- an unaccounted row is neither loaded, rejected, nor a copy of a known event
    or (
        not classified.is_clean
        and classified.quarantine_records = 0
        and known_events.event_id is null
    )
