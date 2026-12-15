{{ config(materialized='table') }}

-- MRR movements per customer and month (spec 5.2). Measured at customer level, so moving
-- between subscriptions or plans is an expansion/contraction, never churn + new.
with customer_months as (
    select
        customer_id,
        month_start,
        mrr_usd as closing_mrr_usd,
        coalesce(
            lag(mrr_usd) over (partition by customer_id order by month_start),
            0
        ) as opening_mrr_usd,
        coalesce(
            max(case when mrr_usd > 0 then 1 else 0 end) over (
                partition by customer_id
                order by month_start
                rows between unbounded preceding and 1 preceding
            ),
            0
        ) = 1 as had_mrr_before
    from {{ ref('int_customer_month_end_mrr') }}
),

-- Involuntary churn: every subscription that contributed MRR at the previous month end
-- has ended with cancellation_reason = 'payment_failed' by this month end.
churn_reasons as (
    select
        current_state.customer_id,
        current_state.month_start,
        count(*) as previously_contributing_subscriptions,
        sum(
            case
                when current_state.status = 'canceled'
                    and current_state.cancellation_reason = 'payment_failed'
                then 1
                else 0
            end
        ) as payment_failed_subscriptions
    from {{ ref('int_subscription_month_end_states') }} as previous_state
    inner join {{ ref('int_subscription_month_end_states') }} as current_state
        on previous_state.subscription_id = current_state.subscription_id
        and current_state.month_start = cast({{ dbt.dateadd('month', 1, 'previous_state.month_start') }} as date)
    where previous_state.is_mrr_contributing
    group by current_state.customer_id, current_state.month_start
),

classified as (
    select
        customer_months.customer_id,
        customer_months.month_start,
        customer_months.opening_mrr_usd,
        customer_months.closing_mrr_usd,
        case
            when customer_months.opening_mrr_usd = 0 and customer_months.closing_mrr_usd > 0
                then case when customer_months.had_mrr_before then 'reactivation' else 'new' end
            when customer_months.opening_mrr_usd > 0 and customer_months.closing_mrr_usd = 0
                then 'churn'
            when customer_months.opening_mrr_usd > 0 and customer_months.closing_mrr_usd > customer_months.opening_mrr_usd
                then 'expansion'
            when customer_months.opening_mrr_usd > 0 and customer_months.closing_mrr_usd < customer_months.opening_mrr_usd
                then 'contraction'
            when customer_months.opening_mrr_usd > 0
                then 'flat'
            else 'inactive'
        end as movement_type,
        coalesce(churn_reasons.previously_contributing_subscriptions, 0) > 0
            and churn_reasons.payment_failed_subscriptions = churn_reasons.previously_contributing_subscriptions
            as all_previous_subscriptions_payment_failed
    from customer_months
    left join churn_reasons
        on customer_months.customer_id = churn_reasons.customer_id
        and customer_months.month_start = churn_reasons.month_start
)

select
    customer_id,
    month_start,
    movement_type,
    case
        when movement_type <> 'churn' then null
        when all_previous_subscriptions_payment_failed then 'involuntary'
        else 'voluntary'
    end as churn_type,
    cast(opening_mrr_usd as decimal(38, 6)) as opening_mrr_usd,
    cast(case when movement_type = 'new' then closing_mrr_usd else 0 end as decimal(38, 6)) as new_mrr_usd,
    cast(case when movement_type = 'reactivation' then closing_mrr_usd else 0 end as decimal(38, 6)) as reactivation_mrr_usd,
    cast(case when movement_type = 'expansion' then closing_mrr_usd - opening_mrr_usd else 0 end as decimal(38, 6)) as expansion_mrr_usd,
    cast(case when movement_type = 'contraction' then opening_mrr_usd - closing_mrr_usd else 0 end as decimal(38, 6)) as contraction_mrr_usd,
    cast(case when movement_type = 'churn' then opening_mrr_usd else 0 end as decimal(38, 6)) as churned_mrr_usd,
    cast(
        case when movement_type = 'churn' and not all_previous_subscriptions_payment_failed then opening_mrr_usd else 0 end
        as decimal(38, 6)
    ) as voluntary_churned_mrr_usd,
    cast(
        case when movement_type = 'churn' and all_previous_subscriptions_payment_failed then opening_mrr_usd else 0 end
        as decimal(38, 6)
    ) as involuntary_churned_mrr_usd,
    cast(closing_mrr_usd as decimal(38, 6)) as closing_mrr_usd
from classified
