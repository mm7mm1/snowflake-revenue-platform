{%- set as_of_date = get_as_of_date() -%}
{%- set window_days = var('volume_anomaly_window_days') | int -%}

-- Daily event volume by business date against the median of the previous N days (days
-- without events count as zero). A median resists the occasional spike that a mean would
-- absorb into the baseline. Days are only judged once the baseline has enough history and
-- volume (var volume_anomaly_min_median): ratios on single-digit counts are noise. Severity
-- of the attached test is warn: an anomaly is a prompt to look, not a reason to block a run.
with daily_counts as (
    select 'billing_events' as source_name, cast(occurred_at as date) as event_date, count(*) as event_count
    from {{ ref('stg_billing__events') }}
    group by 1, 2
    union all
    select 'product_usage_events' as source_name, cast(occurred_at as date) as event_date, count(*) as event_count
    from {{ ref('stg_product__usage_events') }}
    group by 1, 2
),

source_ranges as (
    select source_name, min(event_date) as first_date
    from daily_counts
    group by source_name
),

dense as (
    select
        source_ranges.source_name,
        calendar.date_day as event_date,
        coalesce(daily_counts.event_count, 0) as event_count
    from source_ranges
    inner join {{ ref('dim_date') }} as calendar
        on calendar.date_day >= source_ranges.first_date
        and calendar.date_day <= {{ date_literal(as_of_date) }}
    left join daily_counts
        on source_ranges.source_name = daily_counts.source_name
        and calendar.date_day = daily_counts.event_date
),

-- MEDIAN is not a framed window function on Snowflake, hence the self-join.
baseline as (
    select
        current_day.source_name,
        current_day.event_date,
        count(history.event_date) as history_days,
        cast(median(cast(history.event_count as decimal(38, 6))) as decimal(38, 6)) as trailing_median
    from dense as current_day
    left join dense as history
        on current_day.source_name = history.source_name
        and history.event_date < current_day.event_date
        and history.event_date >= cast({{ dbt.dateadd('day', -window_days, 'current_day.event_date') }} as date)
    group by current_day.source_name, current_day.event_date
)

select
    cast(dense.source_name as varchar) as source_name,
    cast(dense.event_date as date) as event_date,
    cast(dense.event_count as bigint) as event_count,
    cast(baseline.history_days as integer) as history_days,
    baseline.trailing_median,
    {{ decimal_divide('dense.event_count', 'baseline.trailing_median') }} as ratio_to_median,
    cast(
        coalesce(
            baseline.history_days >= {{ var('volume_anomaly_min_history_days') | int }}
            and baseline.trailing_median >= {{ var('volume_anomaly_min_median') }}
            and (
                dense.event_count < baseline.trailing_median * {{ var('volume_anomaly_lower_ratio') }}
                or dense.event_count > baseline.trailing_median * {{ var('volume_anomaly_upper_ratio') }}
            ),
            false
        )
        as boolean
    ) as is_anomaly
from dense
inner join baseline
    on dense.source_name = baseline.source_name
    and dense.event_date = baseline.event_date
