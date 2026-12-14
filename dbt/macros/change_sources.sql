{#-
  Inputs that can change already-built days of the daily facts (specification 4.1). Shared
  by the model SQL (so dbt records the dependencies at parse time) and the pre-hook that
  computes reprocess_from at run time. Rows written by the same process share a clock and a
  watermark column; different writers never share one.
-#}
{% macro retraction_change_source(cdc_source) -%}
    {{ return({
        'relation': source('ops', 'event_retractions'),
        'filter': "source = '" ~ cdc_source ~ "'",
        'date_expr': 'cast(' ~ to_utc_timestamp('occurred_at') ~ ' as date)',
        'loaded_at_expr': to_utc_timestamp('retracted_at'),
        'watermark_column': 'retraction_watermark',
    }) }}
{%- endmacro %}


{% macro snapshot_change_sources() -%}
    {{ return([
        {
            'relation': ref('stg_billing__subscription_events'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'source_watermark',
        },
        {
            'relation': ref('stg_billing__customers'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'source_watermark',
        },
        {
            'relation': ref('stg_crm__accounts'),
            'date_expr': 'cast(modified_at as date)',
            'loaded_at_expr': '_ingested_at',
            'watermark_column': 'crm_watermark',
        },
        retraction_change_source('billing_events'),
    ]) }}
{%- endmacro %}


{% macro usage_change_sources() -%}
    {{ return([
        {
            'relation': ref('stg_product__usage_events'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'source_watermark',
        },
        {
            'relation': ref('stg_billing__customers'),
            'date_expr': 'cast(occurred_at as date)',
            'loaded_at_expr': '_cdc_processed_at',
            'watermark_column': 'billing_watermark',
        },
        {
            'relation': ref('stg_crm__accounts'),
            'date_expr': 'cast(modified_at as date)',
            'loaded_at_expr': '_ingested_at',
            'watermark_column': 'crm_watermark',
        },
        retraction_change_source('product_usage_events'),
    ]) }}
{%- endmacro %}


{#- max(retracted_at) per CDC source, stored in the retraction_watermark column. -#}
{% macro retraction_watermark(cdc_source) -%}
    (select max({{ to_utc_timestamp('retracted_at') }}) from {{ source('ops', 'event_retractions') }} where source = '{{ cdc_source }}')
{%- endmacro %}
