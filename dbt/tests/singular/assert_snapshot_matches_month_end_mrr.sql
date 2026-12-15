-- The incremental daily snapshot, read at each valuation date, must equal the month-end
-- MRR computed directly from version history. Customers without snapshot rows that day
-- (all subscriptions ended earlier) count as zero.
with snapshot as (
    select
        snapshot.customer_id,
        month_end.month_start,
        sum(snapshot.mrr_usd) as mrr_usd
    from {{ ref('fct_daily_subscription_snapshot') }} as snapshot
    inner join (
        select distinct month_start, valuation_date
        from {{ ref('int_customer_month_end_mrr') }}
    ) as month_end
        on snapshot.date_day = month_end.valuation_date
    group by snapshot.customer_id, month_end.month_start
)

select
    coalesce(month_end_mrr.customer_id, snapshot.customer_id) as customer_id,
    coalesce(month_end_mrr.month_start, snapshot.month_start) as month_start,
    month_end_mrr.mrr_usd as month_end_mrr_usd,
    snapshot.mrr_usd as snapshot_mrr_usd
from {{ ref('int_customer_month_end_mrr') }} as month_end_mrr
full outer join snapshot
    on month_end_mrr.customer_id = snapshot.customer_id
    and month_end_mrr.month_start = snapshot.month_start
where coalesce(month_end_mrr.mrr_usd, 0) <> coalesce(snapshot.mrr_usd, 0)
