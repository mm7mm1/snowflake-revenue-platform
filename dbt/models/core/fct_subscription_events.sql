{%- set as_of_date = get_as_of_date() -%}
-- One row per effective subscription event up to as_of_date with what changed versus the previous state.
-- MRR before/after is contracted MRR (constant currency) valued at the event instant, so
-- a discount that expired between two events does not show up as part of this change.
with versions as (
    select * from {{ ref('int_subscription_versions') }}
    where valid_from < {{ day_end_exclusive(date_literal(as_of_date)) }}
),

with_previous as (
    select
        versions.*,
        lag(subscription_key) over (partition by subscription_id order by valid_from, entity_version) as previous_subscription_key,
        lag(status) over (partition by subscription_id order by valid_from, entity_version) as previous_status,
        lag(primary_plan_code) over (partition by subscription_id order by valid_from, entity_version) as previous_plan_code,
        lag(primary_plan_tier) over (partition by subscription_id order by valid_from, entity_version) as previous_plan_tier,
        lag(seats) over (partition by subscription_id order by valid_from, entity_version) as previous_seats,
        lag(item_count) over (partition by subscription_id order by valid_from, entity_version) as previous_item_count,
        lag(has_premium_support) over (partition by subscription_id order by valid_from, entity_version) as previous_has_premium_support,
        lag(cancel_at_period_end) over (partition by subscription_id order by valid_from, entity_version) as previous_cancel_at_period_end,
        lag(coupon_id) over (partition by subscription_id order by valid_from, entity_version) as previous_coupon_id,
        lag(current_period_start) over (partition by subscription_id order by valid_from, entity_version) as previous_period_start
    from versions
),

items as (
    select * from {{ ref('int_subscription_version_items') }}
),

-- State after the event and the previous state, both valued at the event instant.
mrr_after as (
    select
        events.subscription_key,
        sum(
            {{ item_mrr_usd(
                item_mrr_local(
                    'items.unit_amount', 'items.quantity',
                    discount_pct_at('events.valid_from', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end'),
                    'items.interval_months'
                ),
                'items.planning_rate_to_usd'
            ) }}
        ) as items_mrr_usd
    from with_previous as events
    inner join items
        on events.subscription_key = items.subscription_key
    group by events.subscription_key
),

mrr_before as (
    select
        events.subscription_key,
        sum(
            {{ item_mrr_usd(
                item_mrr_local(
                    'items.unit_amount', 'items.quantity',
                    discount_pct_at('events.valid_from', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end'),
                    'items.interval_months'
                ),
                'items.planning_rate_to_usd'
            ) }}
        ) as items_mrr_usd
    from with_previous as events
    inner join items
        on events.previous_subscription_key = items.subscription_key
    group by events.subscription_key
),

classified as (
    select
        events.*,
        case when {{ is_mrr_status('events.status') }} then coalesce(mrr_after.items_mrr_usd, 0) else 0 end as mrr_usd_after,
        case
            when events.previous_subscription_key is null then 0
            when {{ is_mrr_status('events.previous_status') }} then coalesce(mrr_before.items_mrr_usd, 0)
            else 0
        end as mrr_usd_before,
        -- First matching rule wins; ordered from lifecycle transitions to attribute changes.
        case
            when events.previous_subscription_key is null and events.status = 'trialing' then 'trial_started'
            when events.previous_subscription_key is null then 'created'
            when events.previous_status = 'trialing' and events.status = 'active' then 'trial_converted'
            when events.previous_status = 'trialing' and events.status = 'canceled' then 'trial_expired'
            when events.status = 'canceled' and events.previous_status <> 'canceled' then 'canceled'
            when events.previous_status = 'active' and events.status = 'past_due' then 'payment_past_due'
            when events.previous_status = 'past_due' and events.status = 'active' then 'payment_recovered'
            when events.primary_plan_tier > events.previous_plan_tier then 'plan_upgrade'
            when events.primary_plan_tier < events.previous_plan_tier then 'plan_downgrade'
            when events.primary_plan_code <> events.previous_plan_code then 'plan_change'
            when events.seats > events.previous_seats then 'seats_increase'
            when events.seats < events.previous_seats then 'seats_decrease'
            when events.has_premium_support <> events.previous_has_premium_support
                or events.item_count <> events.previous_item_count then 'add_on_change'
            when events.cancel_at_period_end and not events.previous_cancel_at_period_end then 'cancellation_scheduled'
            when not events.cancel_at_period_end and events.previous_cancel_at_period_end then 'cancellation_withdrawn'
            when coalesce(events.coupon_id, '') <> coalesce(events.previous_coupon_id, '') then 'discount_change'
            when events.current_period_start <> events.previous_period_start then 'renewal'
            else 'other'
        end as change_type
    from with_previous as events
    left join mrr_after
        on events.subscription_key = mrr_after.subscription_key
    left join mrr_before
        on events.subscription_key = mrr_before.subscription_key
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
)

select
    cast(classified.subscription_key as varchar) as subscription_key,
    cast(classified.event_id as varchar) as event_id,
    cast(classified.event_type as varchar) as event_type,
    cast(classified.subscription_id as varchar) as subscription_id,
    cast(classified.customer_id as varchar) as customer_id,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(classified.valid_from as timestamp) as occurred_at,
    cast(classified.entity_version as integer) as entity_version,
    cast(classified.version_number as integer) as version_number,
    cast(classified.change_type as varchar) as change_type,
    cast(classified.status as varchar) as status,
    cast(classified.previous_status as varchar) as previous_status,
    cast(classified.primary_plan_code as varchar) as plan_code,
    cast(classified.previous_plan_code as varchar) as previous_plan_code,
    cast(classified.seats as bigint) as seats,
    cast(classified.previous_seats as bigint) as previous_seats,
    cast(classified.cancellation_reason as varchar) as cancellation_reason,
    cast(classified.mrr_usd_before as decimal(38, 6)) as mrr_usd_before,
    cast(classified.mrr_usd_after as decimal(38, 6)) as mrr_usd_after,
    cast(classified.mrr_usd_after - classified.mrr_usd_before as decimal(38, 6)) as mrr_usd_delta
from classified
left join customers
    on classified.customer_id = customers.customer_id
    and customers.valid_from <= classified.valid_from
    and (customers.valid_to is null or customers.valid_to > classified.valid_from)
