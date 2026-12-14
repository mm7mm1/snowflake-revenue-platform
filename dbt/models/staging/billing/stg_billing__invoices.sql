select
    event_id,
    event_type,
    entity_id as invoice_id,
    {{ json_text('payload', 'data.object.customer_id') }} as customer_id,
    {{ json_text('payload', 'data.object.subscription_id') }} as subscription_id,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_text('payload', 'data.object.status') }} as status,
    {{ json_text('payload', 'data.object.billing_reason') }} as billing_reason,
    {{ json_timestamp('payload', 'data.object.invoice_date') }} as invoice_date,
    {{ json_timestamp('payload', 'data.object.due_date') }} as due_date,
    {{ json_timestamp('payload', 'data.object.period_start') }} as period_start,
    {{ json_timestamp('payload', 'data.object.period_end') }} as period_end,
    {{ json_bigint('payload', 'data.object.subtotal') }} as subtotal,
    {{ json_bigint('payload', 'data.object.discount_total') }} as discount_total,
    {{ json_bigint('payload', 'data.object.total') }} as total,
    {{ json_bigint('payload', 'data.object.amount_paid') }} as amount_paid,
    {{ json_bigint('payload', 'data.object.amount_remaining') }} as amount_remaining,
    {{ json_integer('payload', 'data.object.attempt_count') }} as attempt_count,
    {{ json_timestamp('payload', 'data.object.next_payment_attempt') }} as next_payment_attempt,
    -- schema_version 2 addition; tax is out of scope, the field is carried for lineage only.
    {{ json_text('payload', 'data.object.tax_behavior') }} as tax_behavior,
    occurred_at,
    entity_version,
    _cdc_processed_at
from {{ ref('stg_billing__events') }}
where entity_type = 'invoice'
    and not is_superseded
