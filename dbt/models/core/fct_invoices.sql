{%- set as_of_date = get_as_of_date() -%}
-- Latest state per invoice as of as_of_date plus lifecycle timestamps. USD amounts use the spot rate of the
-- invoice date (spec 5); amounts stay in local currency as well because reconciliation is
-- exact only in minor units.
with invoice_events as (
    select * from {{ ref('stg_billing__invoices') }}
    where occurred_at < {{ day_end_exclusive(date_literal(as_of_date)) }}
),

latest as (
    select *
    from invoice_events
    qualify row_number() over (partition by invoice_id order by occurred_at desc, entity_version desc, event_id desc) = 1
),

milestones as (
    select
        invoice_id,
        min(case when event_type = 'invoice.finalized' then occurred_at end) as finalized_at,
        max(case when event_type = 'invoice.paid' then occurred_at end) as paid_at,
        max(case when event_type = 'invoice.voided' then occurred_at end) as voided_at,
        max(case when event_type = 'invoice.marked_uncollectible' then occurred_at end) as marked_uncollectible_at,
        sum(case when event_type = 'invoice.payment_failed' then 1 else 0 end) as payment_failed_events
    from invoice_events
    group by invoice_id
),

customers as (
    select customer_key, customer_id, valid_from, valid_to
    from {{ ref('dim_customer') }}
    where not is_unknown_member
),

joined as (
    select
        latest.*,
        milestones.finalized_at,
        milestones.paid_at,
        milestones.voided_at,
        milestones.marked_uncollectible_at,
        fx.rate_to_usd as fx_rate_to_usd,
        coalesce(customers.customer_key, {{ unknown_member_key() }}) as customer_key
    from latest
    inner join milestones
        on latest.invoice_id = milestones.invoice_id
    left join {{ ref('int_fx_daily_rates') }} as fx
        on latest.currency = fx.currency
        and cast(latest.invoice_date as date) = fx.date_day
    left join customers
        on latest.customer_id = customers.customer_id
        and customers.valid_from <= latest.invoice_date
        and (customers.valid_to is null or customers.valid_to > latest.invoice_date)
)

select
    cast(invoice_id as varchar) as invoice_id,
    cast(customer_id as varchar) as customer_id,
    cast(customer_key as varchar) as customer_key,
    cast(subscription_id as varchar) as subscription_id,
    cast(status as varchar) as status,
    cast(billing_reason as varchar) as billing_reason,
    cast(currency as varchar) as currency,
    cast(invoice_date as timestamp) as invoice_date,
    cast(due_date as timestamp) as due_date,
    cast(period_start as timestamp) as period_start,
    cast(period_end as timestamp) as period_end,
    cast(attempt_count as integer) as attempt_count,
    cast(next_payment_attempt as timestamp) as next_payment_attempt,
    cast(finalized_at as timestamp) as finalized_at,
    cast(paid_at as timestamp) as paid_at,
    cast(voided_at as timestamp) as voided_at,
    cast(marked_uncollectible_at as timestamp) as marked_uncollectible_at,
    cast(subtotal as bigint) as subtotal_minor,
    cast(discount_total as bigint) as discount_total_minor,
    cast(total as bigint) as total_minor,
    cast(amount_paid as bigint) as amount_paid_minor,
    cast(amount_remaining as bigint) as amount_remaining_minor,
    {{ minor_to_major('total') }} as total_local,
    {{ minor_to_major('amount_paid') }} as amount_paid_local,
    {{ minor_to_major('amount_remaining') }} as amount_remaining_local,
    cast(fx_rate_to_usd as decimal(38, 10)) as fx_rate_to_usd,
    {{ round_money(minor_to_major('subtotal') ~ ' * fx_rate_to_usd') }} as subtotal_usd,
    {{ round_money(minor_to_major('discount_total') ~ ' * fx_rate_to_usd') }} as discount_total_usd,
    {{ round_money(minor_to_major('total') ~ ' * fx_rate_to_usd') }} as total_usd,
    {{ round_money(minor_to_major('amount_paid') ~ ' * fx_rate_to_usd') }} as amount_paid_usd,
    {{ round_money(minor_to_major('amount_remaining') ~ ' * fx_rate_to_usd') }} as amount_remaining_usd,
    cast(tax_behavior as varchar) as tax_behavior
from joined
