-- Monthly MRR bridge and retention rates (spec 5.2, 5.3). All rates are exact decimals
-- rounded half away from zero to 6 places; NULL when the denominator is zero.
with movements as (
    select * from {{ ref('int_mrr_movements') }}
),

monthly as (
    select
        month_start,
        sum(opening_mrr_usd) as opening_mrr_usd,
        sum(new_mrr_usd) as new_mrr_usd,
        sum(reactivation_mrr_usd) as reactivation_mrr_usd,
        sum(expansion_mrr_usd) as expansion_mrr_usd,
        sum(contraction_mrr_usd) as contraction_mrr_usd,
        sum(churned_mrr_usd) as churned_mrr_usd,
        sum(voluntary_churned_mrr_usd) as voluntary_churned_mrr_usd,
        sum(involuntary_churned_mrr_usd) as involuntary_churned_mrr_usd,
        sum(closing_mrr_usd) as closing_mrr_usd,
        sum(case when opening_mrr_usd > 0 then 1 else 0 end) as opening_customers,
        sum(case when closing_mrr_usd > 0 then 1 else 0 end) as closing_customers,
        sum(case when movement_type = 'new' then 1 else 0 end) as new_customers,
        sum(case when movement_type = 'reactivation' then 1 else 0 end) as reactivated_customers,
        sum(case when movement_type = 'churn' then 1 else 0 end) as churned_customers,
        sum(case when churn_type = 'voluntary' then 1 else 0 end) as voluntary_churned_customers,
        sum(case when churn_type = 'involuntary' then 1 else 0 end) as involuntary_churned_customers
    from movements
    group by month_start
),

-- Trailing-12-month base: customers with MRR at month m-12, valued at month m.
trailing_base as (
    select
        current_month.month_start,
        sum(base_month.mrr_usd) as base_mrr_usd,
        sum(current_month.mrr_usd) as current_mrr_usd,
        sum(case when current_month.mrr_usd < base_month.mrr_usd then current_month.mrr_usd else base_month.mrr_usd end) as retained_capped_mrr_usd
    from {{ ref('int_customer_month_end_mrr') }} as current_month
    inner join {{ ref('int_customer_month_end_mrr') }} as base_month
        on current_month.customer_id = base_month.customer_id
        and base_month.month_start = cast({{ dbt.dateadd('month', -12, 'current_month.month_start') }} as date)
    where base_month.mrr_usd > 0
    group by current_month.month_start
),

valuation as (
    select distinct month_start, valuation_date, is_complete_month
    from {{ ref('int_customer_month_end_mrr') }}
)

select
    cast(monthly.month_start as date) as month_start,
    cast(valuation.valuation_date as date) as valuation_date,
    cast(valuation.is_complete_month as boolean) as is_complete_month,
    cast(monthly.opening_mrr_usd as decimal(38, 6)) as opening_mrr_usd,
    cast(monthly.new_mrr_usd as decimal(38, 6)) as new_mrr_usd,
    cast(monthly.reactivation_mrr_usd as decimal(38, 6)) as reactivation_mrr_usd,
    cast(monthly.expansion_mrr_usd as decimal(38, 6)) as expansion_mrr_usd,
    cast(monthly.contraction_mrr_usd as decimal(38, 6)) as contraction_mrr_usd,
    cast(monthly.churned_mrr_usd as decimal(38, 6)) as churned_mrr_usd,
    cast(monthly.voluntary_churned_mrr_usd as decimal(38, 6)) as voluntary_churned_mrr_usd,
    cast(monthly.involuntary_churned_mrr_usd as decimal(38, 6)) as involuntary_churned_mrr_usd,
    cast(monthly.closing_mrr_usd as decimal(38, 6)) as closing_mrr_usd,
    cast(monthly.closing_mrr_usd * 12 as decimal(38, 6)) as closing_arr_usd,
    cast(monthly.opening_customers as bigint) as opening_customers,
    cast(monthly.closing_customers as bigint) as closing_customers,
    cast(monthly.new_customers as bigint) as new_customers,
    cast(monthly.reactivated_customers as bigint) as reactivated_customers,
    cast(monthly.churned_customers as bigint) as churned_customers,
    cast(monthly.voluntary_churned_customers as bigint) as voluntary_churned_customers,
    cast(monthly.involuntary_churned_customers as bigint) as involuntary_churned_customers,
    {{ decimal_divide('monthly.churned_customers', 'monthly.opening_customers') }} as logo_churn_rate,
    {{ decimal_divide('monthly.opening_mrr_usd - monthly.churned_mrr_usd - monthly.contraction_mrr_usd', 'monthly.opening_mrr_usd') }} as gross_revenue_retention,
    {{ decimal_divide('monthly.opening_mrr_usd - monthly.churned_mrr_usd - monthly.contraction_mrr_usd + monthly.expansion_mrr_usd', 'monthly.opening_mrr_usd') }} as net_revenue_retention,
    {{ decimal_divide('trailing_base.current_mrr_usd', 'trailing_base.base_mrr_usd') }} as trailing_12m_net_revenue_retention,
    {{ decimal_divide('trailing_base.retained_capped_mrr_usd', 'trailing_base.base_mrr_usd') }} as trailing_12m_gross_revenue_retention
from monthly
inner join valuation
    on monthly.month_start = valuation.month_start
left join trailing_base
    on monthly.month_start = trailing_base.month_start
