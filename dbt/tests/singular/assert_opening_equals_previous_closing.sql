-- opening(m) = closing(m-1) at month level; the first month opens at zero.
with months as (
    select
        month_start,
        opening_mrr_usd,
        lag(closing_mrr_usd) over (order by month_start) as previous_closing_mrr_usd,
        lag(month_start) over (order by month_start) as previous_month_start
    from {{ ref('mart_mrr_monthly') }}
)

select *
from months
where (previous_month_start is null and opening_mrr_usd <> 0)
    or (previous_month_start is not null and opening_mrr_usd <> previous_closing_mrr_usd)
    or (previous_month_start is not null
        and previous_month_start <> cast({{ dbt.dateadd('month', -1, 'month_start') }} as date))
