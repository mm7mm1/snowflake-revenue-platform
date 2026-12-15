{#-
  Lets the end-to-end tests make one named model fail on demand (failure drill: downstream
  models must be skipped and keep their last good content) without editing model SQL.
  Renders to nothing, so no statement is sent, unless var simulate_failure_model names the
  model being built.
-#}
{% macro simulate_failure_guard() -%}
    {%- if execute and var('simulate_failure_model', none) == model.name -%}
        {{ exceptions.raise_compiler_error(
            "simulate_failure_model: failing " ~ model.name ~ " on request"
        ) }}
    {%- endif -%}
{%- endmacro %}
