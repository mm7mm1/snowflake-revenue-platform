{%- set crm_accounts = source('raw', 'crm_accounts') -%}
{%- set crm_columns = [] -%}
{%- if execute -%}
    {%- for column in adapter.get_columns_in_relation(crm_accounts) -%}
        {%- if not column.name.startswith('_') -%}
            {%- do crm_columns.append(column.name | lower) -%}
        {%- endif -%}
    {%- endfor -%}
{%- endif -%}

-- Observed keys versus the schema_version 1 baseline in seed schema_expected_keys:
-- billing data.object keys per entity type, both event envelopes, and the CRM CSV columns
-- present in RAW. New keys are additive drift that the pipeline absorbs (warn); an expected
-- key that no event of an observed entity type carries would break parsing (error).
with billing_object_keys as (
    select
        'billing_events' as source_name,
        events.entity_type,
        object_keys.key as key_name,
        events.occurred_at,
        events.schema_version
    from {{ ref('stg_billing__events') }} as events
    {{ json_object_keys('events.payload', 'data.object', 'object_keys') }}
),

billing_envelope_keys as (
    select
        'billing_events' as source_name,
        'envelope' as entity_type,
        envelope_keys.key as key_name,
        events.occurred_at,
        events.schema_version
    from {{ ref('stg_billing__events') }} as events
    {{ json_object_keys('events.payload', '', 'envelope_keys') }}
),

usage_envelope_keys as (
    select
        'product_usage_events' as source_name,
        'envelope' as entity_type,
        envelope_keys.key as key_name,
        {{ to_utc_timestamp('usage_events.occurred_at') }} as occurred_at,
        cast(null as integer) as schema_version
    from {{ source('clean', 'product_usage_events') }} as usage_events
    {{ json_object_keys('usage_events.payload', '', 'envelope_keys') }}
),

observed as (
    select
        source_name,
        entity_type,
        cast(key_name as varchar) as key_name,
        count(*) as observed_events,
        min(occurred_at) as first_seen_at,
        max(occurred_at) as last_seen_at,
        min(schema_version) as first_schema_version
    from (
        select * from billing_object_keys
        union all
        select * from billing_envelope_keys
        union all
        select * from usage_envelope_keys
    ) as all_keys
    group by source_name, entity_type, cast(key_name as varchar)

    {%- for column_name in crm_columns %}
    union all
    select
        'crm_accounts' as source_name,
        'columns' as entity_type,
        '{{ column_name }}' as key_name,
        cast(null as bigint) as observed_events,
        cast(null as timestamp) as first_seen_at,
        cast(null as timestamp) as last_seen_at,
        cast(null as integer) as first_schema_version
    {%- endfor %}
),

observed_entities as (
    select distinct source_name, entity_type from observed
),

expected as (
    select source_name, entity_type, key_name
    from {{ ref('schema_expected_keys') }}
)

select
    cast(coalesce(observed.source_name, expected.source_name) as varchar) as source_name,
    cast(coalesce(observed.entity_type, expected.entity_type) as varchar) as entity_type,
    cast(coalesce(observed.key_name, expected.key_name) as varchar) as key_name,
    cast(expected.key_name is not null as boolean) as is_expected,
    cast(observed.key_name is not null as boolean) as is_observed,
    cast(observed.observed_events as bigint) as observed_events,
    cast(observed.first_seen_at as timestamp) as first_seen_at,
    cast(observed.last_seen_at as timestamp) as last_seen_at,
    cast(observed.first_schema_version as integer) as first_schema_version,
    cast(
        case
            when expected.key_name is null then 'new_key'
            when observed.key_name is null and observed_entities.entity_type is not null then 'missing_key'
            when observed.key_name is null then 'entity_not_observed'
            else 'expected'
        end
        as varchar
    ) as drift_status
from observed
full outer join expected
    on observed.source_name = expected.source_name
    and observed.entity_type = expected.entity_type
    and observed.key_name = expected.key_name
left join observed_entities
    on expected.source_name = observed_entities.source_name
    and expected.entity_type = observed_entities.entity_type
