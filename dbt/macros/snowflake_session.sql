{#-
  Snowflake cost attribution: every model materialization runs under the query tag
  'srp:<target>:dbt:<model>' so QUERY_HISTORY / QUERY_ATTRIBUTION_HISTORY can be grouped
  by model. Overrides the adapter's set_query_tag (documented extension point); the
  adapter resets the previous tag after each materialization. Tests and hooks keep the
  profile-level tag 'srp:<target>:dbt'. Only dbt-snowflake calls this macro.
-#}
{% macro set_query_tag() -%}
    {%- set node_name = model.name if (model is defined and model and model.name) else none -%}
    {%- if target.type != 'snowflake' or not node_name -%}
        {{ return(none) }}
    {%- endif -%}
    {%- set new_query_tag = 'srp:' ~ target.name ~ ':dbt:' ~ node_name -%}
    {%- set original_query_tag = get_current_query_tag() -%}
    {%- do run_query("alter session set query_tag = '" ~ new_query_tag ~ "'") -%}
    {{ return(original_query_tag) }}
{%- endmacro %}


{#-
  Optional post-hook (Enterprise edition): re-applies the PII masking policy and the
  region row access policy after each rebuild, because CREATE OR REPLACE drops policy
  attachments. Policies live in SECURITY and are created by the security admin, not dbt.
  No-op unless target is Snowflake and var enable_enterprise_policies is true.
-#}
{% macro apply_enterprise_policies(masked_columns=[], row_access_column=none) -%}
    {%- if not execute or target.type != 'snowflake' or not var('enable_enterprise_policies', false) -%}
        {{ return('') }}
    {%- endif -%}
    {%- for column_name in masked_columns -%}
        {%- do run_query(
            "alter table " ~ this ~ " modify column " ~ column_name
            ~ " set masking policy " ~ target.database ~ ".security.pii_string_mask force"
        ) -%}
    {%- endfor -%}
    {%- if row_access_column -%}
        {%- do run_query("alter table " ~ this ~ " drop all row access policies") -%}
        {%- do run_query(
            "alter table " ~ this ~ " add row access policy " ~ target.database
            ~ ".security.customer_region_rap on (" ~ row_access_column ~ ")"
        ) -%}
    {%- endif -%}
    {{ return('') }}
{%- endmacro %}
