-- Payment attempt outcomes and dunning recovery per month of attempt (spec 5.4).
with payments as (
    select * from {{ ref('fct_payments') }}
),

months as (
    select distinct month_start
    from {{ ref('int_customer_month_end_mrr') }}
),

attempts as (
    select
        {{ month_start('attempted_at') }} as month_start,
        count(*) as payment_attempts,
        sum(case when not is_succeeded then 1 else 0 end) as failed_attempts,
        sum(case when is_succeeded then amount_usd else 0 end) as collected_usd
    from payments
    group by 1
),

-- Invoice-level view of attempt 1 (an invoice has at most one first attempt).
first_attempts as (
    select
        payments.invoice_id,
        {{ month_start('payments.attempted_at') }} as month_start,
        not payments.is_succeeded as first_attempt_failed,
        invoices.status = 'paid' as invoice_eventually_paid
    from payments
    left join {{ ref('fct_invoices') }} as invoices
        on payments.invoice_id = invoices.invoice_id
    where payments.is_first_attempt
),

first_attempt_summary as (
    select
        month_start,
        count(*) as first_attempt_invoices,
        sum(case when first_attempt_failed then 1 else 0 end) as first_attempt_failed_invoices,
        sum(case when first_attempt_failed and invoice_eventually_paid then 1 else 0 end) as recovered_invoices
    from first_attempts
    group by month_start
)

select
    cast(months.month_start as date) as month_start,
    cast(coalesce(attempts.payment_attempts, 0) as bigint) as payment_attempts,
    cast(coalesce(attempts.failed_attempts, 0) as bigint) as failed_attempts,
    {{ decimal_divide('attempts.failed_attempts', 'attempts.payment_attempts') }} as payment_failure_rate,
    cast(coalesce(first_attempt_summary.first_attempt_invoices, 0) as bigint) as first_attempt_invoices,
    cast(coalesce(first_attempt_summary.first_attempt_failed_invoices, 0) as bigint) as first_attempt_failed_invoices,
    {{ decimal_divide('first_attempt_summary.first_attempt_failed_invoices', 'first_attempt_summary.first_attempt_invoices') }} as first_attempt_failure_rate,
    cast(coalesce(first_attempt_summary.recovered_invoices, 0) as bigint) as dunning_recovered_invoices,
    {{ decimal_divide('first_attempt_summary.recovered_invoices', 'first_attempt_summary.first_attempt_failed_invoices') }} as dunning_recovery_rate,
    cast(coalesce(attempts.collected_usd, 0) as decimal(38, 6)) as collected_usd
from months
left join attempts
    on months.month_start = attempts.month_start
left join first_attempt_summary
    on months.month_start = first_attempt_summary.month_start
