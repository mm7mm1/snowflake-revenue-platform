with src as (
    select * from {{ source('clean', 'billing_events') }}
),

superseded as (
    -- Every event referenced by a correction is excluded; this resolves chains without
    -- walking them because each link references the event it replaces.
    select distinct supersedes_event_id as event_id
    from src
    where supersedes_event_id is not null
)

select
    src.event_id,
    src.event_type,
    cast(src.schema_version as integer) as schema_version,
    {{ to_utc_timestamp('src.occurred_at') }} as occurred_at,
    {{ to_utc_timestamp('src.emitted_at') }} as emitted_at,
    src.entity_type,
    src.entity_id,
    cast(src.entity_version as integer) as entity_version,
    src.supersedes_event_id,
    {{ json_text('src.payload', 'source_region') }} as source_region,
    src.payload,
    src.payload_hash,
    src._source_file,
    src._source_file_row_number,
    {{ to_utc_timestamp('src._ingested_at') }} as _ingested_at,
    src._cdc_batch_id,
    {{ to_utc_timestamp('src._cdc_processed_at') }} as _cdc_processed_at,
    superseded.event_id is not null as is_superseded
from src
left join superseded
    on src.event_id = superseded.event_id
