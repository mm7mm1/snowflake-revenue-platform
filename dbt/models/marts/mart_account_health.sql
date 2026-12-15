{{ config(post_hook="{{ apply_enterprise_policies(masked_columns=['customer_name'], row_access_column='region') }}") }}
{%- set as_of_date = get_as_of_date() -%}

-- Current health per billing customer as of as_of_date. health_status rules are simple
-- and documented in docs/business-rules.md; they rank accounts for follow-up, they are not
-- a predictive score.
with customers as (
    select *
    from {{ ref('dim_customer') }}
    where is_current
        and not is_unknown_member
),

current_mrr as (
    select
        customer_id,
        sum(mrr_usd) as mrr_usd,
        sum(case when is_mrr_contributing then 1 else 0 end) as active_subscriptions
    from {{ ref('fct_daily_subscription_snapshot') }}
    where date_day = {{ date_literal(as_of_date) }}
    group by customer_id
),

first_mrr_month as (
    select customer_id, min(month_start) as customer_since_month
    from {{ ref('int_customer_month_end_mrr') }}
    where mrr_usd > 0
    group by customer_id
),

usage_30d as (
    select
        customer_id,
        sum(event_count) as usage_events_30d,
        count(*) as active_days_30d,
        max(active_users) as peak_daily_active_users_30d
    from {{ ref('fct_daily_account_usage') }}
    where date_day > cast({{ dbt.dateadd('day', -30, date_literal(as_of_date)) }} as date)
        and date_day <= {{ date_literal(as_of_date) }}
    group by customer_id
),

payments_90d as (
    select
        customer_id,
        sum(case when not is_succeeded then 1 else 0 end) as failed_payments_90d
    from {{ ref('fct_payments') }}
    where cast(attempted_at as date) > cast({{ dbt.dateadd('day', -90, date_literal(as_of_date)) }} as date)
        and cast(attempted_at as date) <= {{ date_literal(as_of_date) }}
    group by customer_id
),

open_invoices as (
    select
        customer_id,
        sum(amount_remaining_usd) as open_invoice_amount_usd,
        max(case when attempt_count > 0 and next_payment_attempt is not null then 1 else 0 end) = 1 as is_in_dunning
    from {{ ref('fct_invoices') }}
    where status = 'open'
    group by customer_id
),

combined as (
    select
        customers.customer_id,
        customers.customer_key,
        customers.customer_name,
        customers.segment,
        customers.region,
        customers.country_code,
        customers.customer_tier,
        first_mrr_month.customer_since_month,
        coalesce(current_mrr.mrr_usd, 0) as current_mrr_usd,
        coalesce(current_mrr.active_subscriptions, 0) as active_subscriptions,
        coalesce(usage_30d.usage_events_30d, 0) as usage_events_30d,
        coalesce(usage_30d.active_days_30d, 0) as active_days_30d,
        coalesce(usage_30d.peak_daily_active_users_30d, 0) as peak_daily_active_users_30d,
        coalesce(payments_90d.failed_payments_90d, 0) as failed_payments_90d,
        coalesce(open_invoices.open_invoice_amount_usd, 0) as open_invoice_amount_usd,
        coalesce(open_invoices.is_in_dunning, false) as is_in_dunning
    from customers
    left join current_mrr on customers.customer_id = current_mrr.customer_id
    left join first_mrr_month on customers.customer_id = first_mrr_month.customer_id
    left join usage_30d on customers.customer_id = usage_30d.customer_id
    left join payments_90d on customers.customer_id = payments_90d.customer_id
    left join open_invoices on customers.customer_id = open_invoices.customer_id
)

select
    cast(customer_id as varchar) as customer_id,
    cast(customer_key as varchar) as customer_key,
    cast(customer_name as varchar) as customer_name,
    cast(segment as varchar) as segment,
    cast(region as varchar) as region,
    cast(country_code as varchar) as country_code,
    cast(customer_tier as varchar) as customer_tier,
    cast({{ date_literal(as_of_date) }} as date) as as_of_date,
    cast(customer_since_month as date) as customer_since_month,
    cast(current_mrr_usd as decimal(38, 6)) as current_mrr_usd,
    cast(current_mrr_usd * 12 as decimal(38, 6)) as current_arr_usd,
    cast(active_subscriptions as bigint) as active_subscriptions,
    cast(usage_events_30d as bigint) as usage_events_30d,
    cast(active_days_30d as bigint) as active_days_30d,
    cast(peak_daily_active_users_30d as bigint) as peak_daily_active_users_30d,
    cast(failed_payments_90d as bigint) as failed_payments_90d,
    cast(open_invoice_amount_usd as decimal(38, 6)) as open_invoice_amount_usd,
    cast(is_in_dunning as boolean) as is_in_dunning,
    cast(
        case
            when current_mrr_usd = 0 then 'inactive'
            when is_in_dunning then 'at_risk'
            when active_days_30d = 0 then 'at_risk'
            when failed_payments_90d > 0 or active_days_30d < 4 then 'watch'
            else 'healthy'
        end
        as varchar
    ) as health_status
from combined
