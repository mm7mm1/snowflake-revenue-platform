-- Monthly cash reconciliation by invoice month and currency, in integer minor units so
-- that the checks are exact: invoice header identity, header vs its lines, and amount_paid
-- vs succeeded payments of the same invoice. Differences are summed as absolute values
-- per invoice so that errors cannot cancel out. Non-zero values are errors.
with invoices as (
    select * from {{ ref('fct_invoices') }}
),

line_totals as (
    select
        invoice_id,
        sum(amount_minor) as lines_amount_minor,
        sum(discount_amount_minor) as lines_discount_minor
    from {{ ref('fct_invoice_lines') }}
    group by invoice_id
),

payment_totals as (
    select
        invoice_id,
        sum(case when is_succeeded then amount_minor else 0 end) as succeeded_payments_minor
    from {{ ref('fct_payments') }}
    group by invoice_id
),

per_invoice as (
    select
        {{ month_start('invoices.invoice_date') }} as month_start,
        invoices.currency,
        invoices.subtotal_minor,
        invoices.discount_total_minor,
        invoices.total_minor,
        invoices.amount_paid_minor,
        coalesce(line_totals.lines_amount_minor, 0) as lines_amount_minor,
        coalesce(line_totals.lines_discount_minor, 0) as lines_discount_minor,
        coalesce(payment_totals.succeeded_payments_minor, 0) as succeeded_payments_minor,
        abs(invoices.subtotal_minor - invoices.discount_total_minor - invoices.total_minor)
            + abs(invoices.total_minor - invoices.amount_paid_minor - invoices.amount_remaining_minor)
            as header_identity_diff_minor,
        abs(coalesce(line_totals.lines_amount_minor, 0) - invoices.subtotal_minor)
            + abs(coalesce(line_totals.lines_discount_minor, 0) - invoices.discount_total_minor)
            as lines_vs_header_diff_minor,
        -- Invoices with total <= 0 are settled without a payment attempt (spec 2.1.4).
        case
            when invoices.total_minor > 0
                then abs(coalesce(payment_totals.succeeded_payments_minor, 0) - invoices.amount_paid_minor)
            else 0
        end as payments_vs_amount_paid_diff_minor
    from invoices
    left join line_totals
        on invoices.invoice_id = line_totals.invoice_id
    left join payment_totals
        on invoices.invoice_id = payment_totals.invoice_id
)

select
    cast(month_start as date) as month_start,
    cast(currency as varchar) as currency,
    cast(count(*) as bigint) as invoices,
    cast(sum(subtotal_minor) as bigint) as invoice_subtotal_minor,
    cast(sum(discount_total_minor) as bigint) as invoice_discount_minor,
    cast(sum(total_minor) as bigint) as invoice_total_minor,
    cast(sum(lines_amount_minor) as bigint) as lines_amount_minor,
    cast(sum(lines_discount_minor) as bigint) as lines_discount_minor,
    cast(sum(amount_paid_minor) as bigint) as invoice_amount_paid_minor,
    cast(sum(succeeded_payments_minor) as bigint) as succeeded_payments_minor,
    cast(sum(header_identity_diff_minor) as bigint) as header_identity_diff_minor,
    cast(sum(lines_vs_header_diff_minor) as bigint) as lines_vs_header_diff_minor,
    cast(sum(payments_vs_amount_paid_diff_minor) as bigint) as payments_vs_amount_paid_diff_minor,
    cast(sum(case when lines_vs_header_diff_minor <> 0 or header_identity_diff_minor <> 0 or payments_vs_amount_paid_diff_minor <> 0 then 1 else 0 end) as bigint) as mismatched_invoices
from per_invoice
group by month_start, currency
