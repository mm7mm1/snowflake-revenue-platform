{#-
  md5 over '|'-joined text values. Callers pass timestamps through timestamp_to_iso_string so
  the same business key hashes identically on Snowflake and DuckDB. NULL parts are encoded
  explicitly so (NULL, 'a') and ('', 'a') do not collide.
-#}
{% macro surrogate_key(expressions) -%}
    {{ return(adapter.dispatch('surrogate_key', 'srp')(expressions)) }}
{%- endmacro %}

{% macro default__surrogate_key(expressions) -%}
    {%- set parts = [] -%}
    {%- for expression in expressions -%}
        {%- do parts.append("coalesce(cast(" ~ expression ~ " as varchar), '__null__')") -%}
    {%- endfor -%}
    md5({{ parts | join(" || '|' || ") }})
{%- endmacro %}

{#- Key of the dimension row that stands for "no matching dimension version". -#}
{% macro unknown_member_key() -%}
    '-1'
{%- endmacro %}
