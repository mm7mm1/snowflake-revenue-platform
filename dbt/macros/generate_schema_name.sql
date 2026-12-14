{#-
  Models land in exactly staging / intermediate / core / marts / monitoring, matching the
  schemas created and granted by the platform (dbt's default would prepend target.schema).
  SRP_SCHEMA_PREFIX gives a developer isolated copies (<prefix>_core, ...) in SRP_DEV; those
  schemas must be pre-created or the role needs CREATE SCHEMA on the database.
-#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {%- set base = (custom_schema_name or target.schema) | trim | lower -%}
    {%- set prefix = env_var('SRP_SCHEMA_PREFIX', '') | trim | lower -%}
    {%- if prefix -%}
        {{ prefix }}_{{ base }}
    {%- else -%}
        {{ base }}
    {%- endif -%}
{%- endmacro %}
