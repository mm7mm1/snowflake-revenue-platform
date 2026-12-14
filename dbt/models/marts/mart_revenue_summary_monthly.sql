-- Contracted vs invoiced vs collected vs refunded vs recognized, per month (spec 5.4).
-- MRR is at constant currency (planning rates); every other amount is USD at the spot
-- rate of its transaction date, so the columns are not expected to reconcile to each other.
with months as (
    select distinct month_start, valuation_date
    from {{ ref('int_customer_month_end_mrr') }}
),

mrr as (
    select month_start, closing_mrr_usd, closing_arr_usd
    from {{ ref('mart_mrr_monthly') }}
),

invoiced as (
    select
        {{ month_start('invoice_date') }} as month_start,
        sum(total_usd) as invoiced_usd
    from {{ ref('fct_invoices') }}
    where status <> 'void'
    group by 1
),

collected as (
    select
        {{ month_start('attempted_at') }} as month_start,
        sum(amount_usd) as collected_usd
    from {{ ref('fct_payments') }}
    where is_succeeded
    group by 1
),

refunded as (
    select
        {{ month_start('refunded_at') }} as month_start,
        sum(amount_usd) as refunds_usd
    from {{ ref('fct_refunds') }}
    group by 1
),

-- Simplified straight-line recognition per day over [period_start, period_end) at the
-- invoice-date spot rate; void and uncollectible invoices are not recognized.
-- Not ASC 606 / IFRS 15 compliant.
recognizable_lines as (
    select
        net_amount_minor,
        fx_rate_to_usd,
        cast(period_start as date) as period_start_date,
        cast(period_end as date) as period_end_date,
        {{ dbt.datediff('cast(period_start as date)', 'cast(period_end as date)', 'day') }} as period_days
    from {{ ref('fct_invoice_lines') }}
    where invoice_status not in ('void', 'uncollectible')
        and period_end > period_start
),

line_months as (
    select
        months.month_start,
        recognizable_lines.net_amount_minor,
        recognizable_lines.fx_rate_to_usd,
        recognizable_lines.period_days,
        {{ dbt.datediff(
            'greatest(recognizable_lines.period_start_date, months.month_start)',
            'least(recognizable_lines.period_end_date, cast(' ~ dbt.dateadd('month', 1, 'months.month_start') ~ ' as date))',
            'day'
        ) }} as overlap_days
    from recognizable_lines
    inner join months
        on months.month_start < recognizable_lines.period_end_date
        and cast({{ dbt.dateadd('month', 1, 'months.month_start') }} as date) > recognizable_lines.period_start_date
),

recognized as (
    select
        month_start,
        sum(
            {{ round_money(
                decimal_divide('net_amount_minor * overlap_days', '100 * period_days', 6) ~ ' * fx_rate_to_usd'
            ) }}
        ) as recognized_revenue_usd
    from line_months
    where overlap_days > 0
    group by month_start
)

select
    cast(months.month_start as date) as month_start,
    cast(months.valuation_date as date) as valuation_date,
    cast(coalesce(mrr.closing_mrr_usd, 0) as decimal(38, 6)) as closing_mrr_usd,
    cast(coalesce(mrr.closing_arr_usd, 0) as decimal(38, 6)) as closing_arr_usd,
    cast(coalesce(invoiced.invoiced_usd, 0) as decimal(38, 6)) as invoiced_usd,
    cast(coalesce(collected.collected_usd, 0) as decimal(38, 6)) as collected_usd,
    cast(coalesce(refunded.refunds_usd, 0) as decimal(38, 6)) as refunds_usd,
    cast(coalesce(collected.collected_usd, 0) - coalesce(refunded.refunds_usd, 0) as decimal(38, 6)) as net_cash_usd,
    {{ decimal_divide('coalesce(refunded.refunds_usd, 0)', 'coalesce(collected.collected_usd, 0)') }} as refund_rate,
    cast(coalesce(recognized.recognized_revenue_usd, 0) as decimal(38, 6)) as recognized_revenue_usd
from months
left join mrr
    on months.month_start = mrr.month_start
left join invoiced
    on months.month_start = invoiced.month_start
left join collected
    on months.month_start = collected.month_start
left join refunded
    on months.month_start = refunded.month_start
left join recognized
    on months.month_start = recognized.month_start
