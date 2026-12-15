{#-
  All modelled timestamps are UTC wall-clock values without a time zone (Snowflake
  TIMESTAMP_NTZ, DuckDB TIMESTAMP). Conversions are explicit so that results never depend
  on the session time zone.
-#}

{#- Typed timestamp column (TIMESTAMP_TZ / TIMESTAMPTZ) -> UTC timestamp without zone. -#}
{% macro to_utc_timestamp(expr) -%}
    {{ return(adapter.dispatch('to_utc_timestamp', 'srp')(expr)) }}
{%- endmacro %}

{% macro snowflake__to_utc_timestamp(expr) -%}
    cast(convert_timezone('UTC', {{ expr }}) as timestamp_ntz)
{%- endmacro %}

{% macro duckdb__to_utc_timestamp(expr) -%}
    (cast({{ expr }} as timestamptz) at time zone 'UTC')
{%- endmacro %}

{% macro default__to_utc_timestamp(expr) -%}
    {{ exceptions.raise_compiler_error("to_utc_timestamp is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#- ISO-8601 text with offset (the contract uses 'Z') -> UTC timestamp without zone. -#}
{% macro parse_iso_timestamp(text_expr) -%}
    {{ return(adapter.dispatch('parse_iso_timestamp', 'srp')(text_expr)) }}
{%- endmacro %}

{% macro snowflake__parse_iso_timestamp(text_expr) -%}
    cast(convert_timezone('UTC', to_timestamp_tz({{ text_expr }})) as timestamp_ntz)
{%- endmacro %}

{% macro duckdb__parse_iso_timestamp(text_expr) -%}
    (cast({{ text_expr }} as timestamptz) at time zone 'UTC')
{%- endmacro %}

{% macro default__parse_iso_timestamp(text_expr) -%}
    {{ exceptions.raise_compiler_error("parse_iso_timestamp is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#- Adapter-independent text form, used inside surrogate keys so keys match across adapters. -#}
{% macro timestamp_to_iso_string(expr) -%}
    {{ return(adapter.dispatch('timestamp_to_iso_string', 'srp')(expr)) }}
{%- endmacro %}

{% macro snowflake__timestamp_to_iso_string(expr) -%}
    to_char({{ expr }}, 'YYYY-MM-DD"T"HH24:MI:SS')
{%- endmacro %}

{% macro duckdb__timestamp_to_iso_string(expr) -%}
    strftime({{ expr }}, '%Y-%m-%dT%H:%M:%S')
{%- endmacro %}

{% macro default__timestamp_to_iso_string(expr) -%}
    {{ exceptions.raise_compiler_error("timestamp_to_iso_string is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{% macro iso_day_of_week(date_expr) -%}
    {{ return(adapter.dispatch('iso_day_of_week', 'srp')(date_expr)) }}
{%- endmacro %}

{% macro snowflake__iso_day_of_week(date_expr) -%}
    dayofweekiso({{ date_expr }})
{%- endmacro %}

{% macro duckdb__iso_day_of_week(date_expr) -%}
    isodow({{ date_expr }})
{%- endmacro %}

{% macro default__iso_day_of_week(date_expr) -%}
    {{ exceptions.raise_compiler_error("iso_day_of_week is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#- Start of the month as a DATE (DuckDB date_trunc returns a TIMESTAMP). -#}
{% macro month_start(expr) -%}
    cast({{ dbt.date_trunc('month', expr) }} as date)
{%- endmacro %}

{#- Midnight that ends the given day, i.e. t_d in specification section 5.1. -#}
{% macro day_end_exclusive(date_expr) -%}
    cast({{ dbt.dateadd('day', 1, 'cast(' ~ date_expr ~ ' as timestamp)') }} as timestamp)
{%- endmacro %}

{% macro date_literal(value) -%}
    cast('{{ value }}' as date)
{%- endmacro %}
