{#-
  Exact decimal arithmetic. DuckDB returns DOUBLE for any '/' (integer or DECIMAL operands)
  and Snowflake truncates division results to a scale derived from the operands, so neither
  native '/' is used for money or rates. Division is done on scaled integers instead.
-#}

{#- Integer type wide enough for scaled intermediate values (up to ~1e32). -#}
{% macro wide_integer_type() -%}
    {{ return(adapter.dispatch('wide_integer_type', 'srp')()) }}
{%- endmacro %}

{% macro snowflake__wide_integer_type() -%}
    number(38, 0)
{%- endmacro %}

{% macro duckdb__wide_integer_type() -%}
    hugeint
{%- endmacro %}

{% macro default__wide_integer_type() -%}
    decimal(38, 0)
{%- endmacro %}


{#- Floor division of two non-negative integers, exact for any size the type can hold. -#}
{% macro integer_floor_divide(numerator, denominator) -%}
    {{ return(adapter.dispatch('integer_floor_divide', 'srp')(numerator, denominator)) }}
{%- endmacro %}

{% macro snowflake__integer_floor_divide(numerator, denominator) -%}
    {#- (n - mod(n, d)) is an exact multiple of d, so the division has no fractional part. -#}
    cast((({{ numerator }}) - mod({{ numerator }}, {{ denominator }})) / ({{ denominator }}) as number(38, 0))
{%- endmacro %}

{% macro duckdb__integer_floor_divide(numerator, denominator) -%}
    (({{ numerator }}) // ({{ denominator }}))
{%- endmacro %}

{% macro default__integer_floor_divide(numerator, denominator) -%}
    {{ exceptions.raise_compiler_error("integer_floor_divide is not implemented for adapter " ~ target.type) }}
{%- endmacro %}


{#-
  numerator / denominator rounded half away from zero to `scale` decimals, as
  DECIMAL(38, scale). Returns NULL when the denominator is zero or either side is NULL.
  Operands may carry up to 12 decimals and must be below 1e14 in absolute value.
  Both operands are scaled by 1e12 to integers; the quotient q = |n| / |d| is rounded with
  floor((2 * |n| * 10^scale + |d|) / (2 * |d|)), which is half-up on the absolute value and
  therefore half away from zero after the sign is restored.
-#}
{% macro decimal_divide(numerator, denominator, scale=6) -%}
    {%- set wide = wide_integer_type() -%}
    {%- set n = "cast(cast(" ~ numerator ~ " as decimal(38, 12)) * 1000000000000 as " ~ wide ~ ")" -%}
    {%- set d = "cast(cast(" ~ denominator ~ " as decimal(38, 12)) * 1000000000000 as " ~ wide ~ ")" -%}
    {%- set unit = "0." ~ ("0" * (scale - 1)) ~ "1" if scale > 0 else "1" -%}
    (case
        when {{ d }} = 0 then null
        else cast(
            cast(
                sign({{ n }}) * sign({{ d }})
                * {{ integer_floor_divide(
                    "abs(" ~ n ~ ") * " ~ (2 * (10 ** scale)) ~ " + abs(" ~ d ~ ")",
                    "2 * abs(" ~ d ~ ")"
                ) }}
            as decimal(38, 0)) * {{ unit }}
        as decimal(38, {{ scale }}))
    end)
{%- endmacro %}


{#- Integer minor units (cents/pence) -> major units, exact. -#}
{% macro minor_to_major(minor_expr) -%}
    cast(cast({{ minor_expr }} as decimal(38, 0)) * 0.01 as decimal(38, 2))
{%- endmacro %}

{#- Product of decimals rounded half away from zero (both adapters round DECIMAL that way). -#}
{% macro round_money(expr, scale=6) -%}
    cast(round({{ expr }}, {{ scale }}) as decimal(38, {{ scale }}))
{%- endmacro %}
