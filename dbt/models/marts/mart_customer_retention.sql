-- Cohort retention (spec 5.3): cohort = month of the first month end with MRR > 0.
with customer_months as (
    select customer_id, month_start, mrr_usd
    from {{ ref('int_customer_month_end_mrr') }}
),

cohorts as (
    select
        customer_id,
        min(month_start) as cohort_month
    from customer_months
    where mrr_usd > 0
    group by customer_id
),

cohort_start as (
    select
        cohorts.cohort_month,
        count(*) as cohort_customers,
        sum(customer_months.mrr_usd) as cohort_starting_mrr_usd
    from cohorts
    inner join customer_months
        on cohorts.customer_id = customer_months.customer_id
        and cohorts.cohort_month = customer_months.month_start
    group by cohorts.cohort_month
),

cohort_months as (
    select
        cohorts.cohort_month,
        {{ dbt.datediff('cohorts.cohort_month', 'customer_months.month_start', 'month') }} as months_since_cohort,
        sum(case when customer_months.mrr_usd > 0 then 1 else 0 end) as retained_customers,
        sum(customer_months.mrr_usd) as mrr_usd
    from cohorts
    inner join customer_months
        on cohorts.customer_id = customer_months.customer_id
        and customer_months.month_start >= cohorts.cohort_month
    group by cohorts.cohort_month, {{ dbt.datediff('cohorts.cohort_month', 'customer_months.month_start', 'month') }}
)

select
    cast(cohort_months.cohort_month as date) as cohort_month,
    cast(cohort_months.months_since_cohort as integer) as months_since_cohort,
    cast(cohort_start.cohort_customers as bigint) as cohort_customers,
    cast(cohort_start.cohort_starting_mrr_usd as decimal(38, 6)) as cohort_starting_mrr_usd,
    cast(cohort_months.retained_customers as bigint) as retained_customers,
    cast(cohort_months.mrr_usd as decimal(38, 6)) as mrr_usd,
    {{ decimal_divide('cohort_months.retained_customers', 'cohort_start.cohort_customers') }} as logo_retention_rate,
    {{ decimal_divide('cohort_months.mrr_usd', 'cohort_start.cohort_starting_mrr_usd') }} as net_revenue_retention_rate
from cohort_months
inner join cohort_start
    on cohort_months.cohort_month = cohort_start.cohort_month
