-- Static calendar; wide enough for annual invoice periods that end after as_of_date.
with days as (
    {{ date_spine(var('calendar_start_date'), var('calendar_end_date')) }}
)

select
    cast(date_day as date) as date_day,
    {{ month_start('date_day') }} as month_start,
    cast({{ dbt.last_day('date_day', 'month') }} as date) as month_end_date,
    cast({{ dbt.last_day('date_day', 'month') }} as date) = date_day as is_month_end,
    {{ day_end_exclusive('date_day') }} as next_day_start_at,
    cast(extract(year from date_day) as integer) as calendar_year,
    cast(extract(quarter from date_day) as integer) as calendar_quarter,
    cast(extract(month from date_day) as integer) as calendar_month,
    cast(extract(day from date_day) as integer) as day_of_month,
    cast({{ iso_day_of_week('date_day') }} as integer) as iso_day_of_week,
    {{ iso_day_of_week('date_day') }} in (6, 7) as is_weekend,
    cast(
        cast(extract(year from date_day) as varchar) || '-'
        || lpad(cast(extract(month from date_day) as varchar), 2, '0')
        as varchar
    ) as year_month
from days
