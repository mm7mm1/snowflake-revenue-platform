-- Lines of the latest invoice snapshot. USD at the invoice-date spot rate of the header.
with lines as (
    select * from {{ ref('stg_billing__invoice_lines') }}
),

invoices as (
    select
        invoice_id,
        customer_id,
        customer_key,
        subscription_id,
        status,
        invoice_date,
        fx_rate_to_usd
    from {{ ref('fct_invoices') }}
)

select
    cast({{ surrogate_key(['lines.invoice_id', 'lines.line_id']) }} as varchar) as invoice_line_key,
    cast(lines.invoice_id as varchar) as invoice_id,
    cast(lines.line_id as varchar) as line_id,
    cast(lines.line_index as integer) as line_index,
    cast(invoices.customer_id as varchar) as customer_id,
    cast(invoices.customer_key as varchar) as customer_key,
    cast(invoices.subscription_id as varchar) as subscription_id,
    cast(invoices.status as varchar) as invoice_status,
    cast(invoices.invoice_date as timestamp) as invoice_date,
    cast(lines.line_type as varchar) as line_type,
    cast(lines.price_id as varchar) as price_id,
    cast(lines.plan_code as varchar) as plan_code,
    cast(lines.quantity as bigint) as quantity,
    cast(lines.period_start as timestamp) as period_start,
    cast(lines.period_end as timestamp) as period_end,
    cast(lines.description as varchar) as description,
    cast(lines.currency as varchar) as currency,
    cast(lines.amount as bigint) as amount_minor,
    cast(lines.discount_amount as bigint) as discount_amount_minor,
    cast(lines.amount - lines.discount_amount as bigint) as net_amount_minor,
    {{ minor_to_major('lines.amount') }} as amount_local,
    {{ minor_to_major('lines.discount_amount') }} as discount_amount_local,
    {{ minor_to_major('lines.amount - lines.discount_amount') }} as net_amount_local,
    cast(invoices.fx_rate_to_usd as decimal(38, 10)) as fx_rate_to_usd,
    {{ round_money(minor_to_major('lines.amount - lines.discount_amount') ~ ' * invoices.fx_rate_to_usd') }} as net_amount_usd
from lines
inner join invoices
    on lines.invoice_id = invoices.invoice_id
