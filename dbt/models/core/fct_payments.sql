{%- set as_of_date = get_as_of_date() -%}
-- One row per payment attempt up to as_of_date. USD at the spot rate of the attempt date.
with payments as (
    select * from {{ ref('stg_billing__payments') }}
    where occurred_at < {{ day_end_exclusive(date_literal(as_of_date)) }}
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
)

select
    cast(payments.payment_id as varchar) as payment_id,
    cast(payments.invoice_id as varchar) as invoice_id,
    cast(payments.customer_id as varchar) as customer_id,
    cast(coalesce(customers.customer_key, {{ unknown_member_key() }}) as varchar) as customer_key,
    cast(payments.attempt_number as integer) as attempt_number,
    cast(payments.attempt_number = 1 as boolean) as is_first_attempt,
    cast(payments.status as varchar) as status,
    cast(payments.status = 'succeeded' as boolean) as is_succeeded,
    cast(payments.failure_code as varchar) as failure_code,
    cast(payments.attempted_at as timestamp) as attempted_at,
    cast(payments.currency as varchar) as currency,
    cast(payments.amount as bigint) as amount_minor,
    {{ minor_to_major('payments.amount') }} as amount_local,
    cast(fx.rate_to_usd as decimal(38, 10)) as fx_rate_to_usd,
    {{ round_money(minor_to_major('payments.amount') ~ ' * fx.rate_to_usd') }} as amount_usd
from payments
left join {{ ref('int_fx_daily_rates') }} as fx
    on payments.currency = fx.currency
    and cast(payments.attempted_at as date) = fx.date_day
left join customers
    on payments.customer_id = customers.customer_id
    and customers.valid_from <= payments.attempted_at
    and (customers.valid_to is null or customers.valid_to > payments.attempted_at)
