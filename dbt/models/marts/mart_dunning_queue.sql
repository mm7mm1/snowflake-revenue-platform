{#-
  Operational queue of invoices currently in dunning. Freshness matters more than a batch
  quality gate here, so on Snowflake this is the project's only dynamic table, refreshed
  from CLEAN within target_lag instead of waiting for the next dbt run. Dynamic tables do
  not support dbt model contracts, so the contract is disabled on every adapter.
  Snowflake prerequisite: change tracking on CLEAN.BILLING_EVENTS and RAW.FX_RATES (the
  transformer role does not own them, so it cannot enable it itself).

  Refresh ownership comes from var dunning_queue_target_lag. Unset (dev, test, CI): no
  TARGET_LAG, so dbt-snowflake 1.12 creates the table with SCHEDULER = DISABLE and runs
  ALTER DYNAMIC TABLE ... REFRESH on every dbt run; Snowflake never refreshes it in the
  background, so idle environments cost nothing. 'downstream' would not work here: with no
  downstream dynamic table Snowflake never refreshes it, and dbt 1.12 skips an unchanged
  dynamic table whose scheduler is enabled. Production sets '1 hour' (SCHEDULER = ENABLE).
-#}
{{
    config(
        materialized=('dynamic_table' if target.type == 'snowflake' else 'table'),
        target_lag=var('dunning_queue_target_lag', none),
        snowflake_warehouse=(var('dynamic_table_warehouse', none) or target.get('warehouse')),
        refresh_mode='AUTO',
        contract={'enforced': false}
    )
}}

with invoice_states as (
    select *
    from {{ ref('stg_billing__invoices') }}
    qualify row_number() over (partition by invoice_id order by occurred_at desc, entity_version desc, event_id desc) = 1
),

last_failures as (
    select
        invoice_id,
        failure_code as last_failure_code,
        attempted_at as last_failed_attempt_at
    from {{ ref('stg_billing__payments') }}
    where status = 'failed'
    qualify row_number() over (partition by invoice_id order by attempt_number desc, attempted_at desc, payment_id desc) = 1
),

-- Latest published spot rate per currency: an operational approximation for prioritising,
-- not a reporting rate.
latest_rates as (
    select currency, rate_to_usd
    from {{ ref('stg_fx__rates') }}
    qualify row_number() over (partition by currency order by rate_date desc) = 1
)

select
    cast(invoice_states.invoice_id as varchar) as invoice_id,
    cast(invoice_states.customer_id as varchar) as customer_id,
    cast(invoice_states.subscription_id as varchar) as subscription_id,
    cast(invoice_states.currency as varchar) as currency,
    cast(invoice_states.invoice_date as timestamp) as invoice_date,
    cast(invoice_states.due_date as timestamp) as due_date,
    cast(invoice_states.attempt_count as integer) as attempt_count,
    cast(invoice_states.next_payment_attempt as timestamp) as next_payment_attempt,
    cast(last_failures.last_failure_code as varchar) as last_failure_code,
    cast(last_failures.last_failed_attempt_at as timestamp) as last_failed_attempt_at,
    {{ minor_to_major('invoice_states.amount_remaining') }} as amount_due_local,
    {{ round_money(
        minor_to_major('invoice_states.amount_remaining')
        ~ ' * (case when invoice_states.currency = \'USD\' then 1 else latest_rates.rate_to_usd end)'
    ) }} as amount_due_usd,
    cast(invoice_states.occurred_at as timestamp) as state_as_of
from invoice_states
left join last_failures
    on invoice_states.invoice_id = last_failures.invoice_id
left join latest_rates
    on invoice_states.currency = latest_rates.currency
where invoice_states.status = 'open'
    and invoice_states.attempt_count > 0
    and invoice_states.next_payment_attempt is not null
