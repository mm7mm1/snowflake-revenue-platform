-- Per delivered file: RAW lines vs rows that reached CLEAN vs quarantined lines. The rest
-- are duplicates dropped by event_id dedup (first delivered copy wins).
with raw_lines as (
    select 'billing_events' as source_name, _source_file, min({{ to_utc_timestamp('_ingested_at') }}) as ingested_at, count(*) as raw_lines
    from {{ source('raw', 'billing_events') }}
    group by 1, 2
    union all
    select 'product_usage_events' as source_name, _source_file, min({{ to_utc_timestamp('_ingested_at') }}) as ingested_at, count(*) as raw_lines
    from {{ source('raw', 'product_usage_events') }}
    group by 1, 2
),

clean_rows as (
    select 'billing_events' as source_name, _source_file, count(*) as clean_rows
    from {{ source('clean', 'billing_events') }}
    group by 1, 2
    union all
    select 'product_usage_events' as source_name, _source_file, count(*) as clean_rows
    from {{ source('clean', 'product_usage_events') }}
    group by 1, 2
),

quarantined as (
    select 'billing_events' as source_name, _source_file, count(*) as quarantined_lines
    from {{ source('quarantine', 'billing_events_rejected') }}
    group by 1, 2
    union all
    select 'product_usage_events' as source_name, _source_file, count(*) as quarantined_lines
    from {{ source('quarantine', 'product_usage_events_rejected') }}
    group by 1, 2
)

select
    cast(raw_lines.source_name as varchar) as source_name,
    cast(raw_lines._source_file as varchar) as source_file,
    cast(raw_lines.ingested_at as timestamp) as ingested_at,
    cast(raw_lines.raw_lines as bigint) as raw_lines,
    cast(coalesce(clean_rows.clean_rows, 0) as bigint) as clean_rows,
    cast(coalesce(quarantined.quarantined_lines, 0) as bigint) as quarantined_lines,
    cast(raw_lines.raw_lines - coalesce(clean_rows.clean_rows, 0) - coalesce(quarantined.quarantined_lines, 0) as bigint) as duplicate_lines,
    {{ decimal_divide(
        'raw_lines.raw_lines - coalesce(clean_rows.clean_rows, 0) - coalesce(quarantined.quarantined_lines, 0)',
        'raw_lines.raw_lines'
    ) }} as duplicate_rate
from raw_lines
left join clean_rows
    on raw_lines.source_name = clean_rows.source_name
    and raw_lines._source_file = clean_rows._source_file
left join quarantined
    on raw_lines.source_name = quarantined.source_name
    and raw_lines._source_file = quarantined._source_file
