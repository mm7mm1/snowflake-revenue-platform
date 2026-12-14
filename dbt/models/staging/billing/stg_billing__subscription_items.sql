with events as (
    select *
    from {{ ref('stg_billing__events') }}
    where entity_type = 'subscription'
        and not is_superseded
)

select
    events.event_id,
    events.entity_id as subscription_id,
    cast(item.index as integer) as item_index,
    {{ json_text('item.value', 'item_id') }} as item_id,
    {{ json_text('item.value', 'price_id') }} as price_id,
    {{ json_text('item.value', 'plan_code') }} as plan_code,
    {{ json_text('item.value', 'billing_interval') }} as billing_interval,
    {{ json_bigint('item.value', 'unit_amount') }} as unit_amount,
    {{ json_bigint('item.value', 'quantity') }} as quantity,
    {{ json_text('events.payload', 'data.object.currency') }} as currency,
    events.occurred_at,
    events.entity_version
from events
{{ json_array_elements('events.payload', 'data.object.items', 'item') }}
