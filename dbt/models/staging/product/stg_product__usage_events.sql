select
    event_id,
    event_name,
    {{ to_utc_timestamp('occurred_at') }} as occurred_at,
    {{ to_utc_timestamp('received_at') }} as received_at,
    customer_id,
    user_id,
    {{ json_text('payload', 'properties.feature') }} as feature,
    {{ json_bigint('payload', 'properties.duration_ms') }} as duration_ms,
    {{ json_text('payload', 'properties.client.platform') }} as client_platform,
    {{ json_text('payload', 'properties.client.app_version') }} as client_app_version,
    _source_file,
    {{ to_utc_timestamp('_ingested_at') }} as _ingested_at,
    {{ to_utc_timestamp('_cdc_processed_at') }} as _cdc_processed_at
from {{ source('clean', 'product_usage_events') }}
