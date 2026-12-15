with events as (
    select *
    from {{ ref('stg_billing__events') }}
    where entity_type = 'price'
        and not is_superseded
)

select
    entity_id as price_id,
    {{ json_text('payload', 'data.object.product_id') }} as product_id,
    {{ json_text('payload', 'data.object.plan_code') }} as plan_code,
    {{ json_text('payload', 'data.object.plan_name') }} as plan_name,
    {{ json_integer('payload', 'data.object.plan_tier') }} as plan_tier,
    {{ json_text('payload', 'data.object.billing_interval') }} as billing_interval,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_bigint('payload', 'data.object.unit_amount') }} as unit_amount,
    {{ json_boolean('payload', 'data.object.active') }} as is_active,
    {{ json_timestamp('payload', 'data.object.created_at') }} as price_created_at,
    event_id,
    occurred_at as last_changed_at,
    entity_version
from events
qualify row_number() over (partition by entity_id order by occurred_at desc, entity_version desc, event_id desc) = 1
