{#-
  as_of_date bounds every time series so a run is reproducible (specification 4.1).
  Returns an ISO date string. The source() call sits outside the execute guard so that
  every caller records the dependency at parse time.
-#}
{% macro get_as_of_date() -%}
    {%- set billing_events = source('clean', 'billing_events') -%}
    {%- set configured = var('as_of_date', none) -%}
    {%- if configured -%}
        {{ return(modules.datetime.date.fromisoformat(configured | string) | string) }}
    {%- endif -%}
    {%- if not execute -%}
        {{ return('2099-12-31') }}
    {%- endif -%}
    {%- set result = run_query(
        "select cast(max(" ~ to_utc_timestamp('occurred_at') ~ ") as date) from " ~ billing_events
    ) -%}
    {%- set value = result.columns[0].values()[0] -%}
    {%- if value is none -%}
        {{ exceptions.raise_compiler_error(
            "as_of_date: " ~ billing_events ~ " is empty; load data first or set var as_of_date"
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
