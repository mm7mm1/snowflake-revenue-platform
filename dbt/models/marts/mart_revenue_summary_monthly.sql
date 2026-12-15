{%- set as_of_date = get_as_of_date() -%}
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

-- Simplified recognition (spec 5.4), not ASC 606 / IFRS 15 compliant. Each line of a
-- non-void, non-uncollectible invoice is recognized straight-line per day at the
-- invoice-date spot rate over its served part [period_start, min(period_end, service end)).
-- Service ends at the subscription's final cancellation (ended_at) if that happened by
-- as_of_date. When a cancellation cuts a line short, the unserved remainder of the invoice
-- net of its 'subscription_canceled' refunds is recognized once, in the month of the
-- cancellation, so an invoice recognizes exactly total - cancellation refunds in all.
subscription_ends as (
    select
        subscription_id,
        cast(coalesce(ended_at, valid_from) as date) as service_end_date
    from {{ ref('int_subscription_versions') }}
    where valid_to is null
        and status = 'canceled'
        and valid_from < {{ day_end_exclusive(date_literal(as_of_date)) }}
),

recognizable_lines as (
    select
        lines.invoice_id,
        lines.net_amount_minor,
        lines.fx_rate_to_usd,
        cast(lines.period_start as date) as period_start_date,
        cast(lines.period_end as date) as period_end_date,
        ends.service_end_date,
        greatest(
            cast(lines.period_start as date),
            least(cast(lines.period_end as date), coalesce(ends.service_end_date, cast(lines.period_end as date)))
        ) as served_end_date,
        {{ dbt.datediff('cast(lines.period_start as date)', 'cast(lines.period_end as date)', 'day') }} as period_days
    from {{ ref('fct_invoice_lines') }} as lines
    left join subscription_ends as ends
        on lines.subscription_id = ends.subscription_id
    where lines.invoice_status not in ('void', 'uncollectible')
        and lines.period_end > lines.period_start
),

line_months as (
    select
        months.month_start,
        recognizable_lines.net_amount_minor,
        recognizable_lines.fx_rate_to_usd,
        recognizable_lines.period_days,
        {{ dbt.datediff(
            'greatest(recognizable_lines.period_start_date, months.month_start)',
            'least(recognizable_lines.served_end_date, cast(' ~ dbt.dateadd('month', 1, 'months.month_start') ~ ' as date))',
            'day'
        ) }} as overlap_days
    from recognizable_lines
    inner join months
        on months.month_start < recognizable_lines.served_end_date
        and cast({{ dbt.dateadd('month', 1, 'months.month_start') }} as date) > recognizable_lines.period_start_date
),

served as (
    select
        month_start,
        sum(
            {{ round_money(
                decimal_divide('net_amount_minor * overlap_days', '100 * period_days', 6) ~ ' * fx_rate_to_usd'
            ) }}
        ) as recognized_usd
    from line_months
    where overlap_days > 0
    group by month_start
),

unserved_by_invoice as (
    select
        invoice_id,
        fx_rate_to_usd,
        service_end_date,
        sum(
            {{ decimal_divide(
                'net_amount_minor * ' ~ dbt.datediff('served_end_date', 'period_end_date', 'day'),
                '100 * period_days', 6
            ) }}
        ) as unserved_local
    from recognizable_lines
    where service_end_date < period_end_date
    group by invoice_id, fx_rate_to_usd, service_end_date
),

cancellation_refunds as (
    select
        invoice_id,
        sum(amount_minor) as refunded_minor
    from {{ ref('fct_refunds') }}
    where reason = 'subscription_canceled'
    group by invoice_id
),

released as (
    select
        {{ month_start('unserved_by_invoice.service_end_date') }} as month_start,
        sum(
            {{ round_money(
                '(unserved_by_invoice.unserved_local - ' ~ minor_to_major('coalesce(cancellation_refunds.refunded_minor, 0)')
                ~ ') * unserved_by_invoice.fx_rate_to_usd'
            ) }}
        ) as recognized_usd
    from unserved_by_invoice
    left join cancellation_refunds
        on unserved_by_invoice.invoice_id = cancellation_refunds.invoice_id
    group by 1
),

recognized as (
    select month_start, sum(recognized_usd) as recognized_revenue_usd
    from (
        select month_start, recognized_usd from served
        union all
        select month_start, recognized_usd from released
    ) as parts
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
