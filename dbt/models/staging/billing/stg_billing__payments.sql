-- One event per attempt; the latest snapshot per payment_id wins if corrected.
select
    entity_id as payment_id,
    {{ json_text('payload', 'data.object.invoice_id') }} as invoice_id,
    {{ json_text('payload', 'data.object.customer_id') }} as customer_id,
    {{ json_bigint('payload', 'data.object.amount') }} as amount,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_text('payload', 'data.object.status') }} as status,
    {{ json_text('payload', 'data.object.failure_code') }} as failure_code,
    {{ json_integer('payload', 'data.object.attempt_number') }} as attempt_number,
    {{ json_timestamp('payload', 'data.object.attempted_at') }} as attempted_at,
    event_id,
    event_type,
    occurred_at,
    _cdc_processed_at
from {{ ref('stg_billing__events') }}
where entity_type = 'payment'
    and not is_superseded
qualify row_number() over (partition by entity_id order by occurred_at desc, entity_version desc, event_id desc) = 1
