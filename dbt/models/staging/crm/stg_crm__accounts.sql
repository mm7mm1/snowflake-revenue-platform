{%- set crm_accounts = source('raw', 'crm_accounts') -%}
{#- customer_tier is added by the source from schema_change_date (spec 2.3); RAW gains the
    column through schema evolution, so it may not exist yet. -#}
{%- set has_customer_tier = relation_has_column(crm_accounts, 'customer_tier') -%}

with typed as (
    select
        nullif(trim(account_id), '') as account_id,
        nullif(trim(account_name), '') as account_name,
        nullif(trim(billing_customer_id), '') as billing_customer_id,
        upper(nullif(trim(segment), '')) as segment,
        nullif(trim(industry), '') as industry,
        upper(nullif(trim(country_code), '')) as country_code,
        upper(nullif(trim(region), '')) as region,
        nullif(trim(employee_band), '') as employee_band,
        {% if has_customer_tier -%}
        lower(nullif(trim(customer_tier), '')) as customer_tier,
        {%- else -%}
        cast(null as varchar) as customer_tier,
        {%- endif %}
        coalesce(lower(trim(is_deleted)) = 'true', false) as is_deleted,
        {{ parse_iso_timestamp('nullif(trim(modified_at), \'\')') }} as modified_at,
        _source_file,
        _source_file_row_number,
        {{ to_utc_timestamp('_ingested_at') }} as _ingested_at
    from {{ crm_accounts }}
)

-- One row per account version. The same version can be exported twice (full first export,
-- re-delivery); the most recently ingested copy wins.
select *
from typed
where account_id is not null
    and modified_at is not null
qualify row_number() over (
    partition by account_id, modified_at
    order by _ingested_at desc, _source_file desc, _source_file_row_number desc
) = 1
