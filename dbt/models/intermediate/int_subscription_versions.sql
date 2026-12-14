{{ config(materialized='table') }}

-- Effective subscription state history: one row per non-superseded event that can be the
-- state of the subscription at some instant. When two events share occurred_at only the
-- higher entity_version is ever visible (spec 5.1 orders by (occurred_at, entity_version)),
-- so the lower one would form a zero-length interval and is dropped.
with events as (
    select *
    from {{ ref('stg_billing__subscription_events') }}
    qualify row_number() over (
        partition by subscription_id, occurred_at
        order by entity_version desc, event_id desc
    ) = 1
),

items as (
    select
        items.event_id,
        items.item_index,
        items.price_id,
        items.plan_code,
        items.billing_interval,
        items.quantity,
        prices.plan_tier
    from {{ ref('stg_billing__subscription_items') }} as items
    left join {{ ref('stg_billing__prices') }} as prices
        on items.price_id = prices.price_id
),

item_summary as (
    select
        event_id,
        count(*) as item_count,
        -- All items share one interval (spec 2.1.3); max() only collapses identical values.
        max(billing_interval) as billing_interval,
        max(case when plan_code = 'premium_support' then 1 else 0 end) = 1 as has_premium_support
    from items
    group by event_id
),

-- The base plan is the non add-on item with the highest tier; it labels the version.
primary_item as (
    select
        event_id,
        price_id as primary_price_id,
        plan_code as primary_plan_code,
        plan_tier as primary_plan_tier,
        quantity as seats
    from items
    where plan_code <> 'premium_support'
    qualify row_number() over (
        partition by event_id
        order by plan_tier desc nulls last, item_index
    ) = 1
)

select
    {{ surrogate_key(['events.subscription_id', 'events.entity_version']) }} as subscription_key,
    events.subscription_id,
    events.customer_id,
    events.event_id,
    events.event_type,
    events.entity_version,
    row_number() over (
        partition by events.subscription_id
        order by events.occurred_at, events.entity_version
    ) as version_number,
    events.occurred_at as valid_from,
    lead(events.occurred_at) over (
        partition by events.subscription_id
        order by events.occurred_at, events.entity_version
    ) as valid_to,
    events.status,
    events.currency,
    item_summary.billing_interval,
    {{ interval_months('item_summary.billing_interval') }} as interval_months,
    primary_item.primary_price_id,
    primary_item.primary_plan_code,
    primary_item.primary_plan_tier,
    primary_item.seats,
    coalesce(item_summary.item_count, 0) as item_count,
    coalesce(item_summary.has_premium_support, false) as has_premium_support,
    events.coupon_id,
    events.discount_percent_off,
    events.discount_duration,
    events.discount_start,
    events.discount_end,
    events.trial_start,
    events.trial_end,
    events.current_period_start,
    events.current_period_end,
    events.cancel_at_period_end,
    events.canceled_at,
    events.ended_at,
    events.cancellation_reason,
    events.start_date,
    events.collection_method,
    events._cdc_processed_at
from events
left join item_summary
    on events.event_id = item_summary.event_id
left join primary_item
    on events.event_id = primary_item.event_id
