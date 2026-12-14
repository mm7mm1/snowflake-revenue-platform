-- For every customer the movements over all months add up to the latest month-end MRR,
-- so no movement is lost or double counted across months.
with totals as (
    select
        customer_id,
        sum(new_mrr_usd + reactivation_mrr_usd + expansion_mrr_usd - contraction_mrr_usd - churned_mrr_usd) as net_movement_usd
    from {{ ref('int_mrr_movements') }}
    group by customer_id
),

latest as (
    select customer_id, closing_mrr_usd
    from {{ ref('int_mrr_movements') }}
    qualify row_number() over (partition by customer_id order by month_start desc) = 1
)

select totals.customer_id, totals.net_movement_usd, latest.closing_mrr_usd
from totals
inner join latest
    on totals.customer_id = latest.customer_id
where totals.net_movement_usd <> latest.closing_mrr_usd
