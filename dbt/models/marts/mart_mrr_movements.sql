-- Customer-month MRR movements with the customer attributes valid at the valuation date.
with movements as (
    select * from {{ ref('int_mrr_movements') }}
),

valuation as (
    select customer_id, month_start, valuation_date
    from {{ ref('int_customer_month_end_mrr') }}
),

customers as (
    select customer_key, customer_id, valid_from, valid_to, segment, region, country_code
    from {{ ref('dim_customer') }}
    where not is_unknown_member
)

select
    cast(movements.customer_id as varchar) as customer_id,
    cast(movements.month_start as date) as month_start,
    cast(valuation.valuation_date as date) as valuation_date,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(coalesce(customers.segment, 'UNKNOWN') as varchar) as segment,
    cast(coalesce(customers.region, 'UNKNOWN') as varchar) as region,
    cast(customers.country_code as varchar) as country_code,
    cast(movements.movement_type as varchar) as movement_type,
    cast(movements.churn_type as varchar) as churn_type,
    cast(movements.opening_mrr_usd as decimal(38, 6)) as opening_mrr_usd,
    cast(movements.new_mrr_usd as decimal(38, 6)) as new_mrr_usd,
    cast(movements.reactivation_mrr_usd as decimal(38, 6)) as reactivation_mrr_usd,
    cast(movements.expansion_mrr_usd as decimal(38, 6)) as expansion_mrr_usd,
    cast(movements.contraction_mrr_usd as decimal(38, 6)) as contraction_mrr_usd,
    cast(movements.churned_mrr_usd as decimal(38, 6)) as churned_mrr_usd,
    cast(movements.voluntary_churned_mrr_usd as decimal(38, 6)) as voluntary_churned_mrr_usd,
    cast(movements.involuntary_churned_mrr_usd as decimal(38, 6)) as involuntary_churned_mrr_usd,
    cast(movements.closing_mrr_usd as decimal(38, 6)) as closing_mrr_usd
from movements
inner join valuation
    on movements.customer_id = valuation.customer_id
    and movements.month_start = valuation.month_start
left join customers
    on movements.customer_id = customers.customer_id
    and customers.valid_from < {{ day_end_exclusive('valuation.valuation_date') }}
    and (customers.valid_to is null or customers.valid_to >= {{ day_end_exclusive('valuation.valuation_date') }})
