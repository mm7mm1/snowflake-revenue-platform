{{ config(materialized='table') }}
{%- set as_of_date = get_as_of_date() -%}

-- Subscription state and MRR at each month end (spec 5.1), computed directly from the
-- version history. This path is deliberately independent of the incremental daily
-- snapshot so that a singular test can compare the two.
-- The month containing as_of_date is valued at as_of_date (is_complete_month = false).
with versions as (
    select * from {{ ref('int_subscription_versions') }}
),

valuation_points as (
    select
        month_start,
        least(month_end_date, {{ date_literal(as_of_date) }}) as valuation_date,
        {{ day_end_exclusive('least(month_end_date, ' ~ date_literal(as_of_date) ~ ')') }} as valuation_at,
        month_end_date <= {{ date_literal(as_of_date) }} as is_complete_month
    from {{ ref('dim_date') }}
    where date_day = month_start
        and month_start <= {{ date_literal(as_of_date) }}
),

subscriptions as (
    select
        subscription_id,
        max(customer_id) as customer_id,
        min(valid_from) as first_valid_from
    from versions
    group by subscription_id
),

subscription_months as (
    select
        subscriptions.subscription_id,
        subscriptions.customer_id,
        valuation_points.month_start,
        valuation_points.valuation_date,
        valuation_points.valuation_at,
        valuation_points.is_complete_month
    from subscriptions
    inner join valuation_points
        on valuation_points.month_start >= {{ month_start('subscriptions.first_valid_from') }}
),

-- State at the end of valuation_date: the version with valid_from < t_d <= valid_to.
states as (
    select
        subscription_months.*,
        versions.subscription_key,
        versions.status,
        versions.cancellation_reason,
        versions.currency
    from subscription_months
    left join versions
        on subscription_months.subscription_id = versions.subscription_id
        and versions.valid_from < subscription_months.valuation_at
        and (versions.valid_to is null or versions.valid_to >= subscription_months.valuation_at)
),

item_values as (
    select
        states.subscription_id,
        states.month_start,
        {{ item_mrr_usd(
            item_mrr_local(
                'items.unit_amount',
                'items.quantity',
                discount_pct_before('states.valuation_at', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end'),
                'items.interval_months'
            ),
            'items.planning_rate_to_usd'
        ) }} as item_mrr_usd
    from states
    inner join {{ ref('int_subscription_version_items') }} as items
        on states.subscription_key = items.subscription_key
),

subscription_values as (
    select
        subscription_id,
        month_start,
        sum(item_mrr_usd) as items_mrr_usd
    from item_values
    group by subscription_id, month_start
)

select
    states.subscription_id,
    states.customer_id,
    states.month_start,
    states.valuation_date,
    states.is_complete_month,
    states.subscription_key,
    states.status,
    states.cancellation_reason,
    states.currency,
    coalesce({{ is_mrr_status('states.status') }}, false) as is_mrr_contributing,
    cast(
        case
            when {{ is_mrr_status('states.status') }} then coalesce(subscription_values.items_mrr_usd, 0)
            else 0
        end
        as decimal(38, 6)
    ) as mrr_usd
from states
left join subscription_values
    on states.subscription_id = subscription_values.subscription_id
    and states.month_start = subscription_values.month_start
