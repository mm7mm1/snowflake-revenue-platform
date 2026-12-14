{#- Snowflake: OPS.DBT_RUN_RESULTS is created by the platform SQL and the transformer role
    only holds INSERT on it, so the hook must not issue DDL there. -#}
{% macro ensure_dbt_run_results_table(relation) -%}
    {{ return(adapter.dispatch('ensure_dbt_run_results_table', 'srp')(relation)) }}
{%- endmacro %}

{% macro snowflake__ensure_dbt_run_results_table(relation) -%}
{%- endmacro %}

{% macro default__ensure_dbt_run_results_table(relation) -%}
    {%- do run_query("create schema if not exists " ~ relation.include(identifier=false)) -%}
    {%- do run_query(
        "create table if not exists " ~ relation ~ " ("
        ~ "invocation_id varchar not null, "
        ~ "run_started_at timestamp not null, "
        ~ "command varchar, "
        ~ "target_name varchar, "
        ~ "dbt_version varchar, "
        ~ "node_unique_id varchar not null, "
        ~ "node_name varchar, "
        ~ "resource_type varchar, "
        ~ "status varchar, "
        ~ "execution_time_s decimal(18, 3), "
        ~ "rows_affected bigint, "
        ~ "failures bigint, "
        ~ "message varchar)"
    ) -%}
{%- endmacro %}


{#- Quoted SQL text literal. Snowflake treats backslash as an escape character inside
    single-quoted strings; DuckDB follows the SQL standard and does not. -#}
{% macro sql_string_literal(value, max_length=2000) -%}
    {%- if value is none -%}
        {{ return('null') }}
    {%- endif -%}
    {{ return(adapter.dispatch('sql_string_literal', 'srp')((value | string)[:max_length])) }}
{%- endmacro %}

{% macro snowflake__sql_string_literal(text) -%}
    {{ return("'" ~ (text | replace("\\", "\\\\") | replace("'", "''")) ~ "'") }}
{%- endmacro %}

{% macro default__sql_string_literal(text) -%}
    {{ return("'" ~ (text | replace("'", "''")) ~ "'") }}
{%- endmacro %}
