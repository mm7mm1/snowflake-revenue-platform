{{ config(materialized='table') }}

-- customer_mrr(m) of spec 5.2: every month from the customer's first subscription event
-- to the as_of month, including zero months (trial, after churn).
select
    customer_id,
    month_start,
    valuation_date,
    is_complete_month,
    cast(sum(mrr_usd) as decimal(38, 6)) as mrr_usd,
    sum(case when is_mrr_contributing then 1 else 0 end) as contributing_subscription_count
from {{ ref('int_subscription_month_end_states') }}
group by customer_id, month_start, valuation_date, is_complete_month
