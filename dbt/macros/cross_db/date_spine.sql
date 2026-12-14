{#-
  One row per day between two literal dates (inclusive), column `date_day` of type DATE.
  Literals keep the row count known at compile time, which Snowflake GENERATOR requires.
-#}
{% macro date_spine(start_date, end_date) -%}
    {%- set start = modules.datetime.date.fromisoformat(start_date | string) -%}
    {%- set stop = modules.datetime.date.fromisoformat(end_date | string) -%}
    {%- if stop < start -%}
        {{ exceptions.raise_compiler_error("date_spine: end_date " ~ stop ~ " is before start_date " ~ start) }}
    {%- endif -%}
    {{ return(adapter.dispatch('date_spine', 'srp')(start, stop, (stop - start).days + 1)) }}
{%- endmacro %}

{% macro snowflake__date_spine(start, stop, day_count) -%}
    select
        cast(dateadd(day, row_number() over (order by seq4()) - 1, cast('{{ start }}' as date)) as date) as date_day
    from table(generator(rowcount => {{ day_count }}))
{%- endmacro %}

{% macro duckdb__date_spine(start, stop, day_count) -%}
    select cast(generate_series as date) as date_day
    from generate_series(cast('{{ start }}' as date), cast('{{ stop }}' as date), interval 1 day)
{%- endmacro %}

{% macro default__date_spine(start, stop, day_count) -%}
    {{ exceptions.raise_compiler_error("date_spine is not implemented for adapter " ~ target.type) }}
{%- endmacro %}
