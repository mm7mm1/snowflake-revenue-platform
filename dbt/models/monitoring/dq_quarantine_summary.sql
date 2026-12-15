-- Quarantined records by source, error code and quarantine date.
with rejected as (
    select 'billing_events' as source_name, error_code, quarantined_at, resolved_at
    from {{ source('quarantine', 'billing_events_rejected') }}
    union all
    select 'product_usage_events' as source_name, error_code, quarantined_at, resolved_at
    from {{ source('quarantine', 'product_usage_events_rejected') }}
)

select
    cast(source_name as varchar) as source_name,
    cast(error_code as varchar) as error_code,
    cast({{ to_utc_timestamp('quarantined_at') }} as date) as quarantine_date,
    cast(count(*) as bigint) as rejected_records,
    cast(sum(case when resolved_at is null then 1 else 0 end) as bigint) as unresolved_records,
    cast(min({{ to_utc_timestamp('quarantined_at') }}) as timestamp) as first_quarantined_at,
    cast(max({{ to_utc_timestamp('quarantined_at') }}) as timestamp) as last_quarantined_at
from rejected
group by 1, 2, 3
