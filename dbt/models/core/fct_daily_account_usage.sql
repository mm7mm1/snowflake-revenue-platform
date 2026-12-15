{{
    config(
        materialized='incremental',
        incremental_strategy='range_replace',
        on_schema_change='append_new_columns'
    )
}}
{%- set as_of_date = get_as_of_date() -%}
{#- Same range replacement as fct_daily_subscription_snapshot. Usage, billing customer events,
    CRM rows and the retractions of each CDC source are written independently, so each has its
    own watermark. Billing and CRM matter only because they move customer_key. -#}
{%- set change_sources = usage_change_sources() -%}

-- One row per customer and UTC day with at least one usage event (sparse).
with events as (
    select
        cast(occurred_at as date) as date_day,
        customer_id,
        user_id,
        event_name,
        duration_ms
    from {{ ref('stg_product__usage_events') }}
    where cast(occurred_at as date) <= {{ date_literal(as_of_date) }}
        {{ range_replace_filter('cast(occurred_at as date)', change_sources, var('usage_lookback_days')) }}
),

daily as (
    select
        date_day,
        customer_id,
        count(*) as event_count,
        count(distinct user_id) as active_users,
        sum(case when event_name = 'login' then 1 else 0 end) as login_count,
        sum(case when event_name = 'dashboard_viewed' then 1 else 0 end) as dashboard_view_count,
        sum(case when event_name = 'report_created' then 1 else 0 end) as report_created_count,
        sum(case when event_name = 'export_run' then 1 else 0 end) as export_run_count,
        sum(case when event_name = 'api_call' then 1 else 0 end) as api_call_count,
        sum(duration_ms) as total_duration_ms
    from events
    group by date_day, customer_id
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
),

watermarks as (
    select
        (select max(_cdc_processed_at) from {{ ref('stg_product__usage_events') }}) as source_watermark,
        (select max(_cdc_processed_at) from {{ ref('stg_billing__events') }}) as billing_watermark,
        (select max(_ingested_at) from {{ ref('stg_crm__accounts') }}) as crm_watermark,
        {{ retraction_watermark('product_usage_events') }} as retraction_watermark,
        {{ retraction_watermark('billing_events') }} as billing_retraction_watermark
)

select
    cast(daily.date_day as date) as date_day,
    cast(daily.customer_id as varchar) as customer_id,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(daily.event_count as bigint) as event_count,
    cast(daily.active_users as bigint) as active_users,
    cast(daily.login_count as bigint) as login_count,
    cast(daily.dashboard_view_count as bigint) as dashboard_view_count,
    cast(daily.report_created_count as bigint) as report_created_count,
    cast(daily.export_run_count as bigint) as export_run_count,
    cast(daily.api_call_count as bigint) as api_call_count,
    cast(daily.total_duration_ms as bigint) as total_duration_ms,
    cast(watermarks.source_watermark as timestamp) as source_watermark,
    cast(watermarks.billing_watermark as timestamp) as billing_watermark,
    cast(watermarks.crm_watermark as timestamp) as crm_watermark,
    cast(watermarks.retraction_watermark as timestamp) as retraction_watermark,
    cast(watermarks.billing_retraction_watermark as timestamp) as billing_retraction_watermark
from daily
left join customers
    on daily.customer_id = customers.customer_id
    and customers.valid_from < {{ day_end_exclusive('daily.date_day') }}
    and (customers.valid_to is null or customers.valid_to >= {{ day_end_exclusive('daily.date_day') }})
cross join watermarks
