{{
    config(
        materialized='incremental',
        incremental_strategy='delete+insert',
        unique_key='date_day',
        on_schema_change='fail'
    )
}}
{%- set as_of_date = get_as_of_date() -%}
{#-
  Change-driven reprocessing (spec 4.1). Subscription and billing customer events share
  the billing CDC clock (source_watermark); CRM rows are loaded by a different process and
  carry their own clock (crm_watermark), because late CRM data moves customer_key.
-#}
{%- set reprocess_from = incremental_reprocess_from(
    [
        {
            'relation': ref('stg_billing__subscription_events'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'source_watermark',
        },
        {
            'relation': ref('stg_billing__customers'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'source_watermark',
        },
        {
            'relation': ref('stg_crm__accounts'),
            'date_expr': 'cast(modified_at as date)',
            'loaded_at_expr': '_ingested_at',
            'watermark_column': 'crm_watermark',
        },
    ],
    var('snapshot_lookback_days'),
    as_of_date,
) -%}

-- Subscription state and MRR at the end of every day (spec 5.1). Every run recomputes all
-- subscriptions for all days >= reprocess_from, so the result equals a full refresh.
-- A subscription has rows from the day of its first event until as_of_date, or until the
-- day it reaches its final 'canceled' state.
with versions as (
    select * from {{ ref('int_subscription_versions') }}
),

subscription_end as (
    select
        subscription_id,
        case
            when status = 'canceled' then cast(valid_from as date)
            else {{ date_literal(as_of_date) }}
        end as last_snapshot_day
    from versions
    where valid_to is null
),

-- A version is the end-of-day state for d in [date(valid_from), date(valid_to) - 1]:
-- valid_from < d + 1 day <= valid_to. Versions that start and end on the same day are
-- never an end-of-day state and produce no rows.
version_days as (
    select
        calendar.date_day,
        calendar.next_day_start_at,
        versions.*
    from versions
    inner join subscription_end
        on versions.subscription_id = subscription_end.subscription_id
    inner join {{ ref('dim_date') }} as calendar
        on calendar.date_day >= cast(versions.valid_from as date)
        and (versions.valid_to is null or calendar.date_day < cast(versions.valid_to as date))
        and calendar.date_day <= subscription_end.last_snapshot_day
        and calendar.date_day <= {{ date_literal(as_of_date) }}
    {%- if reprocess_from %}
        and calendar.date_day >= {{ date_literal(reprocess_from) }}
    {%- endif %}
),

item_values as (
    select
        version_days.subscription_key,
        version_days.date_day,
        sum(
            {{ item_mrr_local(
                'items.unit_amount', 'items.quantity',
                discount_pct_before('version_days.next_day_start_at', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end'),
                'items.interval_months'
            ) }}
        ) as items_mrr_local,
        sum(
            {{ item_mrr_usd(
                item_mrr_local(
                    'items.unit_amount', 'items.quantity',
                    discount_pct_before('version_days.next_day_start_at', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end'),
                    'items.interval_months'
                ),
                'items.planning_rate_to_usd'
            ) }}
        ) as items_mrr_usd,
        max(
            {{ discount_pct_before('version_days.next_day_start_at', 'items.discount_percent_off', 'items.discount_start', 'items.discount_end') }}
        ) as discount_percent_applied
    from version_days
    inner join {{ ref('int_subscription_version_items') }} as items
        on version_days.subscription_key = items.subscription_key
    group by version_days.subscription_key, version_days.date_day
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
),

watermarks as (
    select
        (select max(_cdc_processed_at) from {{ ref('stg_billing__events') }}) as source_watermark,
        (select max(_ingested_at) from {{ ref('stg_crm__accounts') }}) as crm_watermark
)

select
    cast(version_days.date_day as date) as date_day,
    cast(version_days.subscription_id as varchar) as subscription_id,
    cast(version_days.customer_id as varchar) as customer_id,
    cast(version_days.subscription_key as varchar) as subscription_key,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(version_days.status as varchar) as status,
    cast(version_days.currency as varchar) as currency,
    cast(version_days.billing_interval as varchar) as billing_interval,
    cast(version_days.primary_plan_code as varchar) as plan_code,
    cast(version_days.seats as bigint) as seats,
    cast(coalesce(item_values.discount_percent_applied, 0) as integer) as discount_percent_applied,
    cast({{ is_mrr_status('version_days.status') }} as boolean) as is_mrr_contributing,
    cast(
        case when {{ is_mrr_status('version_days.status') }} then coalesce(item_values.items_mrr_local, 0) else 0 end
        as decimal(38, 6)
    ) as mrr_local,
    cast(
        case when {{ is_mrr_status('version_days.status') }} then coalesce(item_values.items_mrr_usd, 0) else 0 end
        as decimal(38, 6)
    ) as mrr_usd,
    cast(watermarks.source_watermark as timestamp) as source_watermark,
    cast(watermarks.crm_watermark as timestamp) as crm_watermark
from version_days
left join item_values
    on version_days.subscription_key = item_values.subscription_key
    and version_days.date_day = item_values.date_day
left join customers
    on version_days.customer_id = customers.customer_id
    and customers.valid_from < version_days.next_day_start_at
    and (customers.valid_to is null or customers.valid_to >= version_days.next_day_start_at)
cross join watermarks
