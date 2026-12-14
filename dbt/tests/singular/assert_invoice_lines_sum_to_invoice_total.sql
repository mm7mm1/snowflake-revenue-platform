-- Invoice invariants of spec 2.1.4 on the modelled data, in exact minor units:
-- subtotal = sum(line amount), discount_total = sum(line discount),
-- total = subtotal - discount_total, amount_remaining = total - amount_paid.
with lines as (
    select
        invoice_id,
        sum(amount_minor) as lines_amount_minor,
        sum(discount_amount_minor) as lines_discount_minor
    from {{ ref('fct_invoice_lines') }}
    group by invoice_id
)

select
    invoices.invoice_id,
    invoices.subtotal_minor,
    lines.lines_amount_minor,
    invoices.discount_total_minor,
    lines.lines_discount_minor,
    invoices.total_minor
from {{ ref('fct_invoices') }} as invoices
left join lines
    on invoices.invoice_id = lines.invoice_id
where coalesce(lines.lines_amount_minor, 0) <> invoices.subtotal_minor
    or coalesce(lines.lines_discount_minor, 0) <> invoices.discount_total_minor
    or invoices.total_minor <> invoices.subtotal_minor - invoices.discount_total_minor
    or invoices.amount_remaining_minor <> invoices.total_minor - invoices.amount_paid_minor
