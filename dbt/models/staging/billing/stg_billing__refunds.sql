select
    entity_id as refund_id,
    {{ json_text('payload', 'data.object.payment_id') }} as payment_id,
    {{ json_text('payload', 'data.object.invoice_id') }} as invoice_id,
    {{ json_text('payload', 'data.object.customer_id') }} as customer_id,
    {{ json_bigint('payload', 'data.object.amount') }} as amount,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_text('payload', 'data.object.reason') }} as reason,
    {{ json_timestamp('payload', 'data.object.refunded_at') }} as refunded_at,
    event_id,
    occurred_at,
    _cdc_processed_at
from {{ ref('stg_billing__events') }}
where entity_type = 'refund'
    and not is_superseded
qualify row_number() over (partition by entity_id order by occurred_at desc, entity_version desc, event_id desc) = 1
