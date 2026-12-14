-- One row per price (prices are immutable; a price change is a new price_id).
select
    cast(price_id as varchar) as price_id,
    cast(product_id as varchar) as product_id,
    cast(plan_code as varchar) as plan_code,
    cast(plan_name as varchar) as plan_name,
    cast(plan_tier as integer) as plan_tier,
    cast(plan_tier = 0 as boolean) as is_add_on,
    cast(billing_interval as varchar) as billing_interval,
    cast({{ interval_months('billing_interval') }} as integer) as interval_months,
    cast(currency as varchar) as currency,
    cast(unit_amount as bigint) as unit_amount_minor,
    {{ minor_to_major('unit_amount') }} as unit_amount_local,
    {{ decimal_divide(minor_to_major('unit_amount'), interval_months('billing_interval'), 6) }} as monthly_list_price_local,
    cast(is_active as boolean) as is_active,
    cast(price_created_at as timestamp) as price_created_at
from {{ ref('stg_billing__prices') }}
