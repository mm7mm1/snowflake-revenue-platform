{#-
  JSON access shared by Snowflake (VARIANT) and DuckDB (JSON). Paths are dot-separated
  object keys such as 'data.object.status'. Typed access always goes through the text
  value followed by an explicit cast, so both adapters apply the same conversion rules.
-#}

{% macro json_text(json_expr, path) -%}
    {{ return(adapter.dispatch('json_text', 'srp')(json_expr, path)) }}
{%- endmacro %}

{% macro snowflake__json_text(json_expr, path) -%}
    ({{ json_expr }}:{{ path }}::varchar)
{%- endmacro %}

{% macro duckdb__json_text(json_expr, path) -%}
    json_extract_string({{ json_expr }}, '$.{{ path }}')
{%- endmacro %}

{% macro default__json_text(json_expr, path) -%}
    {{ exceptions.raise_compiler_error("json_text is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{% macro json_bigint(json_expr, path) -%}
    cast({{ json_text(json_expr, path) }} as bigint)
{%- endmacro %}

{% macro json_integer(json_expr, path) -%}
    cast({{ json_text(json_expr, path) }} as integer)
{%- endmacro %}

{% macro json_boolean(json_expr, path) -%}
    cast({{ json_text(json_expr, path) }} as boolean)
{%- endmacro %}

{% macro json_timestamp(json_expr, path) -%}
    {{ parse_iso_timestamp(json_text(json_expr, path)) }}
{%- endmacro %}


{#- Emits a lateral join fragment (starting with a comma) that yields one row per element of
    the JSON array at `path`. Columns: <alias>.value (JSON element), <alias>.index (0-based).
    A missing or null array yields no rows. -#}
{% macro json_array_elements(json_expr, path, alias) -%}
    {{ return(adapter.dispatch('json_array_elements', 'srp')(json_expr, path, alias)) }}
{%- endmacro %}

{% macro snowflake__json_array_elements(json_expr, path, alias) -%}
    , lateral flatten(input => {{ json_expr }}:{{ path }}) as {{ alias }}
{%- endmacro %}

{% macro duckdb__json_array_elements(json_expr, path, alias) -%}
    , lateral (
        select
            unnest(json_extract({{ json_expr }}, '$.{{ path }}[*]')) as value,
            generate_subscripts(json_extract({{ json_expr }}, '$.{{ path }}[*]'), 1) - 1 as index
    ) as {{ alias }}
{%- endmacro %}

{% macro default__json_array_elements(json_expr, path, alias) -%}
    {{ exceptions.raise_compiler_error("json_array_elements is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#- Lateral join fragment yielding one row per key of the JSON object at `path` (the document
    itself when path is empty). Column: <alias>.key. Used by schema drift detection. -#}
{% macro json_object_keys(json_expr, path, alias) -%}
    {{ return(adapter.dispatch('json_object_keys', 'srp')(json_expr, path, alias)) }}
{%- endmacro %}

{% macro snowflake__json_object_keys(json_expr, path, alias) -%}
    , lateral flatten(input => {{ json_expr }}{% if path %}:{{ path }}{% endif %}) as {{ alias }}
{%- endmacro %}

{% macro duckdb__json_object_keys(json_expr, path, alias) -%}
    , lateral (
        select unnest(json_keys({{ json_expr }}{% if path %}, '$.{{ path }}'{% endif %})) as key
    ) as {{ alias }}
{%- endmacro %}

{% macro default__json_object_keys(json_expr, path, alias) -%}
    {{ exceptions.raise_compiler_error("json_object_keys is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#- NULL instead of an error for text that is not valid JSON (RAW lines can be truncated). -#}
{% macro try_parse_json(text_expr) -%}
    {{ return(adapter.dispatch('try_parse_json', 'srp')(text_expr)) }}
{%- endmacro %}

{% macro snowflake__try_parse_json(text_expr) -%}
    try_parse_json({{ text_expr }})
{%- endmacro %}

{% macro duckdb__try_parse_json(text_expr) -%}
    try_cast({{ text_expr }} as json)
{%- endmacro %}

{% macro default__try_parse_json(text_expr) -%}
    {{ exceptions.raise_compiler_error("try_parse_json is not implemented for adapter " ~ target.type) }}
{%- endmacro %}
