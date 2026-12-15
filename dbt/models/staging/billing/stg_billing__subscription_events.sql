select
    event_id,
    event_type,
    entity_id as subscription_id,
    {{ json_text('payload', 'data.object.customer_id') }} as customer_id,
    {{ json_text('payload', 'data.object.status') }} as status,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_text('payload', 'data.object.discount.coupon_id') }} as coupon_id,
    {{ json_integer('payload', 'data.object.discount.percent_off') }} as discount_percent_off,
    {{ json_text('payload', 'data.object.discount.duration') }} as discount_duration,
    {{ json_integer('payload', 'data.object.discount.duration_in_months') }} as discount_duration_in_months,
    {{ json_timestamp('payload', 'data.object.discount.start') }} as discount_start,
    {{ json_timestamp('payload', 'data.object.discount.end') }} as discount_end,
    {{ json_timestamp('payload', 'data.object.trial_start') }} as trial_start,
    {{ json_timestamp('payload', 'data.object.trial_end') }} as trial_end,
    {{ json_timestamp('payload', 'data.object.current_period_start') }} as current_period_start,
    {{ json_timestamp('payload', 'data.object.current_period_end') }} as current_period_end,
    {{ json_boolean('payload', 'data.object.cancel_at_period_end') }} as cancel_at_period_end,
    {{ json_timestamp('payload', 'data.object.canceled_at') }} as canceled_at,
    {{ json_timestamp('payload', 'data.object.ended_at') }} as ended_at,
    {{ json_text('payload', 'data.object.cancellation_reason') }} as cancellation_reason,
    {{ json_timestamp('payload', 'data.object.start_date') }} as start_date,
    {{ json_timestamp('payload', 'data.object.created_at') }} as subscription_created_at,
    -- schema_version 2 addition; absent (NULL) before schema_change_date.
    {{ json_text('payload', 'data.object.collection_method') }} as collection_method,
    schema_version,
    occurred_at,
    entity_version,
    _cdc_processed_at
from {{ ref('stg_billing__events') }}
where entity_type = 'subscription'
    and not is_superseded
