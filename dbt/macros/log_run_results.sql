{#-
  on-run-end hook: one row per executed node in OPS.DBT_RUN_RESULTS. On Snowflake the table
  is created by the platform SQL (the transformer role only has INSERT on it); locally the
  hook creates it. A failing insert fails the invocation on purpose: an unaudited run should
  not look successful.
-#}

{% macro dbt_run_results_relation() -%}
    {#- Built through the adapter so the database name is quoted per adapter policy (a local
        file name can be a reserved word). -#}
    {{ return(api.Relation.create(database=target.database, schema='ops', identifier='dbt_run_results')) }}
{%- endmacro %}

{% macro log_run_results(results) -%}
    {%- if not execute or results | length == 0 -%}
        {{ return('') }}
    {%- endif -%}
    {%- do ensure_dbt_run_results_table(dbt_run_results_relation()) -%}

    {%- set rows = [] -%}
    {%- for result in results -%}
        {%- set response = result.adapter_response or {} -%}
        {%- set rows_affected = response.get('rows_affected') -%}
        {#- The range_replace block on Snowflake returns one status row, not a row count. -#}
        {%- if target.type == 'snowflake' and result.node.config.incremental_strategy == 'range_replace' -%}
            {%- set rows_affected = none -%}
        {%- endif -%}
        {%- do rows.append(
            "("
            ~ sql_string_literal(invocation_id) ~ ", "
            ~ "cast('" ~ run_started_at.strftime('%Y-%m-%d %H:%M:%S') ~ "' as timestamp), "
            ~ sql_string_literal(flags.WHICH) ~ ", "
            ~ sql_string_literal(target.name) ~ ", "
            ~ sql_string_literal(dbt_version) ~ ", "
            ~ sql_string_literal(result.node.unique_id) ~ ", "
            ~ sql_string_literal(result.node.name) ~ ", "
            ~ sql_string_literal(result.node.resource_type) ~ ", "
            ~ sql_string_literal(result.status) ~ ", "
            ~ (("%.3f" | format(result.execution_time)) if result.execution_time is not none else "null") ~ ", "
            ~ (rows_affected if rows_affected is not none and rows_affected >= 0 else "null") ~ ", "
            ~ (result.failures if result.failures is not none else "null") ~ ", "
            ~ sql_string_literal(result.message)
            ~ ")"
        ) -%}
    {%- endfor -%}

    insert into {{ dbt_run_results_relation() }} (
        invocation_id, run_started_at, command, target_name, dbt_version, node_unique_id,
        node_name, resource_type, status, execution_time_s, rows_affected, failures, message
    )
    values
    {{ rows | join(",\n    ") }}
{%- endmacro %}
