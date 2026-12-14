select
    event_id,
    event_type,
    entity_id as customer_id,
    {{ json_text('payload', 'data.object.crm_account_id') }} as crm_account_id,
    {{ json_text('payload', 'data.object.email') }} as email,
    {{ json_text('payload', 'data.object.name') }} as customer_name,
    {{ json_text('payload', 'data.object.currency') }} as currency,
    {{ json_text('payload', 'data.object.country_code') }} as country_code,
    {{ json_timestamp('payload', 'data.object.created_at') }} as customer_created_at,
    occurred_at,
    entity_version,
    _cdc_processed_at
from {{ ref('stg_billing__events') }}
where entity_type = 'customer'
    and not is_superseded
