{#-
  The single definition of as_of_date (specification 4.1), used by every model that bounds a
  time series: the staging roots, the daily facts, month-end states and FX days. Returns an
  ISO date string.

  Explicit var as_of_date wins (scheduled production runs and historical reruns pass it).
  Otherwise: the max occurred_at date of CLEAN billing rows committed before this dbt
  invocation started (run_started_at). Every model of one invocation therefore derives the
  same date even when CDC commits while dbt is running; without the filter, models built a
  few minutes apart could disagree (for example FX days ending before a payment's date).
  The source() call sits outside the execute guard so that every caller records the
  dependency at parse time.
-#}
{% macro get_as_of_date() -%}
    {%- set configured = var('as_of_date', none) -%}
    {%- if configured -%}
        {{ return(modules.datetime.date.fromisoformat(configured | string) | string) }}
    {%- endif -%}
    {#- Referenced only when needed, so unit tests that set as_of_date need no source fixture. -#}
    {%- set billing_events = source('clean', 'billing_events') -%}
    {%- if not execute -%}
        {{ return('2099-12-31') }}
    {%- endif -%}
    {%- set started = run_started_at.astimezone(modules.pytz.utc).strftime('%Y-%m-%d %H:%M:%S.%f') -%}
    {%- set result = run_query(
        "select cast(max(" ~ to_utc_timestamp('occurred_at') ~ ") as date) from " ~ billing_events
        ~ " where " ~ to_utc_timestamp('_cdc_processed_at') ~ " <= cast('" ~ started ~ "' as timestamp)"
    ) -%}
    {%- set value = result.columns[0].values()[0] -%}
    {%- if value is none -%}
        {{ exceptions.raise_compiler_error(
            "as_of_date: " ~ billing_events ~ " has no rows committed before this run; "
            ~ "load data first or set var as_of_date"
        ) }}
    {%- endif -%}
    {{ return(value | string) }}
{%- endmacro %}


{#- True when the relation currently has a column with this name (case-insensitive). Used to
    absorb additive source schema changes (spec 2.5) without failing before they arrive. -#}
{% macro relation_has_column(relation, column_name) -%}
    {%- if not execute -%}
        {{ return(false) }}
    {%- endif -%}
    {%- for column in adapter.get_columns_in_relation(relation) -%}
        {%- if column.name | lower == column_name | lower -%}
            {{ return(true) }}
        {%- endif -%}
    {%- endfor -%}
    {{ return(false) }}
{%- endmacro %}
