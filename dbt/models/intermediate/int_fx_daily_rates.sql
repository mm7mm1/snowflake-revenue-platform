{{ config(materialized='table') }}
{%- set as_of_date = get_as_of_date() -%}

-- Spot rates for every calendar day up to as_of_date: foreign currencies from their first
-- published rate (weekends and holidays carry the last rate forward), USD = 1 on every day
-- of the calendar, so a USD transaction never depends on FX files having arrived.
with rates as (
    select
        currency,
        rate_date,
        rate_to_usd,
        lead(rate_date) over (partition by currency order by rate_date) as next_rate_date
    from {{ ref('stg_fx__rates') }}
    where currency <> 'USD'
),

calendar as (
    select date_day
    from {{ ref('dim_date') }}
    where date_day <= {{ date_literal(as_of_date) }}
),

foreign_currencies as (
    select
        calendar.date_day,
        rates.currency,
        rates.rate_to_usd,
        rates.rate_date as source_rate_date
    from calendar
    inner join rates
        on calendar.date_day >= rates.rate_date
        and (rates.next_rate_date is null or calendar.date_day < rates.next_rate_date)
),

usd as (
    select
        date_day,
        'USD' as currency,
        cast(1 as decimal(38, 10)) as rate_to_usd,
        date_day as source_rate_date
    from calendar
)

select
    date_day,
    currency,
    cast(rate_to_usd as decimal(38, 10)) as rate_to_usd,
    source_rate_date,
    source_rate_date < date_day as is_forward_filled
from foreign_currencies

union all

select
    date_day,
    currency,
    rate_to_usd,
    source_rate_date,
    false as is_forward_filled
from usd
