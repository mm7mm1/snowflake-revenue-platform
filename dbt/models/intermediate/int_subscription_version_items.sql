-- Item lines of each effective subscription version with everything the MRR formula
-- needs except the valuation instant (the discount window depends on it).
select
    versions.subscription_key,
    versions.subscription_id,
    versions.customer_id,
    versions.valid_from,
    versions.valid_to,
    versions.status,
    versions.currency,
    versions.interval_months,
    versions.discount_percent_off,
    versions.discount_start,
    versions.discount_end,
    items.item_index,
    items.item_id,
    items.price_id,
    items.plan_code,
    items.unit_amount,
    items.quantity,
    planning_rates.rate_to_usd as planning_rate_to_usd
from {{ ref('int_subscription_versions') }} as versions
inner join {{ ref('stg_billing__subscription_items') }} as items
    on versions.event_id = items.event_id
left join {{ ref('fx_planning_rates') }} as planning_rates
    on versions.currency = planning_rates.currency
