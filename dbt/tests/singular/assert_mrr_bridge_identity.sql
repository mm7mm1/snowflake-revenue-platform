-- closing = opening + new + reactivation + expansion - contraction - churn, exactly, for
-- every customer-month and every month of the mart (spec 5.2).
select 'customer' as level, customer_id, month_start
from {{ ref('int_mrr_movements') }}
where closing_mrr_usd <> opening_mrr_usd + new_mrr_usd + reactivation_mrr_usd
    + expansion_mrr_usd - contraction_mrr_usd - churned_mrr_usd
    or churned_mrr_usd <> voluntary_churned_mrr_usd + involuntary_churned_mrr_usd

union all

select 'month' as level, cast(null as varchar) as customer_id, month_start
from {{ ref('mart_mrr_monthly') }}
where closing_mrr_usd <> opening_mrr_usd + new_mrr_usd + reactivation_mrr_usd
    + expansion_mrr_usd - contraction_mrr_usd - churned_mrr_usd
    or churned_mrr_usd <> voluntary_churned_mrr_usd + involuntary_churned_mrr_usd
