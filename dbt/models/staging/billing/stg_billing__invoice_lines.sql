-- Lines come from the latest invoice snapshot only: every invoice event carries the full
-- line array, so flattening all events would repeat each line once per status change.
with latest_invoice_events as (
    select *
    from {{ ref('stg_billing__events') }}
    where entity_type = 'invoice'
        and not is_superseded
    qualify row_number() over (partition by entity_id order by occurred_at desc, entity_version desc, event_id desc) = 1
)

select
    latest_invoice_events.entity_id as invoice_id,
    cast(line.index as integer) as line_index,
    {{ json_text('line.value', 'line_id') }} as line_id,
    {{ json_text('line.value', 'line_type') }} as line_type,
    {{ json_text('line.value', 'price_id') }} as price_id,
    {{ json_text('line.value', 'plan_code') }} as plan_code,
    {{ json_bigint('line.value', 'quantity') }} as quantity,
    {{ json_bigint('line.value', 'amount') }} as amount,
    {{ json_bigint('line.value', 'discount_amount') }} as discount_amount,
    {{ json_timestamp('line.value', 'period_start') }} as period_start,
    {{ json_timestamp('line.value', 'period_end') }} as period_end,
    {{ json_text('line.value', 'description') }} as description,
    {{ json_text('latest_invoice_events.payload', 'data.object.currency') }} as currency,
    latest_invoice_events.event_id as source_event_id
from latest_invoice_events
{{ json_array_elements('latest_invoice_events.payload', 'data.object.lines', 'line') }}
