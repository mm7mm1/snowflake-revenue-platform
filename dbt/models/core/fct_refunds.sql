{%- set as_of_date = get_as_of_date() -%}
-- One row per refund up to as_of_date. USD at the spot rate of the refund date.
with refunds as (
    select * from {{ ref('stg_billing__refunds') }}
    where occurred_at < {{ day_end_exclusive(date_literal(as_of_date)) }}
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
)

select
    cast(refunds.refund_id as varchar) as refund_id,
    cast(refunds.payment_id as varchar) as payment_id,
    cast(refunds.invoice_id as varchar) as invoice_id,
    cast(refunds.customer_id as varchar) as customer_id,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(refunds.reason as varchar) as reason,
    cast(refunds.refunded_at as timestamp) as refunded_at,
    cast(refunds.currency as varchar) as currency,
    cast(refunds.amount as bigint) as amount_minor,
    {{ minor_to_major('refunds.amount') }} as amount_local,
    cast(fx.rate_to_usd as decimal(38, 10)) as fx_rate_to_usd,
    {{ round_money(minor_to_major('refunds.amount') ~ ' * fx.rate_to_usd') }} as amount_usd
from refunds
left join {{ ref('int_fx_daily_rates') }} as fx
    on refunds.currency = fx.currency
    and cast(refunds.refunded_at as date) = fx.date_day
left join customers
    on refunds.customer_id = customers.customer_id
    and customers.valid_from <= refunds.refunded_at
    and (customers.valid_to is null or customers.valid_to > refunds.refunded_at)
