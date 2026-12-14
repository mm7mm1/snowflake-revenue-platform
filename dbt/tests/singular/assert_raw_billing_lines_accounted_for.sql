-- Every RAW billing line processed by CDC is accounted for exactly once:
-- the CLEAN row it produced, a quarantine record, or a duplicate of an event_id that is in
-- CLEAN (raw = clean + quarantine + duplicates). Lines ingested after the start of the last
-- successful CDC run may still be waiting for CDC and are not judged.
with raw_lines as (
    select
        raw_line,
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

clean_positions as (
    select _source_file, _source_file_row_number, event_id
    from {{ source('clean', 'billing_events') }}
),

quarantine_positions as (
    select _source_file, _source_file_row_number, count(*) as records
    from {{ source('quarantine', 'billing_events_rejected') }}
    group by _source_file, _source_file_row_number
),

classified as (
    select
        raw_lines._source_file,
        raw_lines._source_file_row_number,
        clean_positions.event_id is not null as is_clean,
        coalesce(quarantine_positions.records, 0) as quarantine_records,
        {{ json_text(try_parse_json('raw_lines.raw_line'), 'event_id') }} as parsed_event_id
    from raw_lines
    left join clean_positions
        on raw_lines._source_file = clean_positions._source_file
        and raw_lines._source_file_row_number = clean_positions._source_file_row_number
    left join quarantine_positions
        on raw_lines._source_file = quarantine_positions._source_file
        and raw_lines._source_file_row_number = quarantine_positions._source_file_row_number
)

select classified.*
from classified
left join (select distinct event_id from clean_positions) as clean_events
    on classified.parsed_event_id = clean_events.event_id
where
    -- a line must not be both loaded and rejected, nor rejected twice
    (classified.is_clean and classified.quarantine_records > 0)
    or classified.quarantine_records > 1
    -- an unaccounted line is neither loaded, rejected, nor a duplicate of a loaded event
    or (
        not classified.is_clean
        and classified.quarantine_records = 0
        and clean_events.event_id is null
    )
