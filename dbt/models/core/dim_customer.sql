{{ config(post_hook="{{ apply_enterprise_policies(masked_columns=['email', 'customer_name']) }}") }}

-- SCD2 customer dimension built from retained history (billing customer events + every
-- CRM account version in RAW) instead of dbt snapshots, so it can be rebuilt from RAW at
-- any time with identical results. A new version starts at every source change.
with billing as (
    select *
    from {{ ref('stg_billing__customers') }}
    qualify row_number() over (
        partition by customer_id, occurred_at
        order by entity_version desc, event_id desc
    ) = 1
),

first_seen as (
    select
        customer_id,
        min(occurred_at) as first_seen_at
    from billing
    group by customer_id
),

crm as (
    select * from {{ ref('stg_crm__accounts') }}
),

-- CRM knows the billing id it belongs to; billing's crm_account_id is the fallback link.
-- One account per customer is assumed; the lowest account_id wins deterministically.
account_links as (
    select customer_id, account_id
    from (
        select billing_customer_id as customer_id, account_id, 1 as link_priority
        from crm
        where billing_customer_id is not null
        union all
        select customer_id, crm_account_id as account_id, 2 as link_priority
        from billing
        where crm_account_id is not null
    ) as candidate_links
    qualify row_number() over (
        partition by customer_id
        order by link_priority, account_id
    ) = 1
),

crm_versions as (
    select
        account_links.customer_id,
        crm.*
    from crm
    inner join account_links
        on crm.account_id = account_links.account_id
),

-- CRM data can arrive late (the account is created days after the billing customer) or
-- describe a time before the billing customer existed; such changes take effect when the
-- billing customer first appears.
change_points as (
    select customer_id, occurred_at as changed_at
    from billing
    union
    select
        crm_versions.customer_id,
        greatest(crm_versions.modified_at, first_seen.first_seen_at) as changed_at
    from crm_versions
    inner join first_seen
        on crm_versions.customer_id = first_seen.customer_id
),

versions as (
    select
        customer_id,
        changed_at as valid_from,
        lead(changed_at) over (partition by customer_id order by changed_at) as valid_to,
        row_number() over (partition by customer_id order by changed_at) as version_number
    from change_points
),

with_billing as (
    select
        versions.*,
        billing.crm_account_id as billing_crm_account_id,
        billing.customer_name,
        billing.email,
        billing.currency,
        billing.country_code as billing_country_code,
        billing.customer_created_at
    from versions
    inner join billing
        on versions.customer_id = billing.customer_id
        and billing.occurred_at <= versions.valid_from
    qualify row_number() over (
        partition by versions.customer_id, versions.valid_from
        order by billing.occurred_at desc, billing.entity_version desc, billing.event_id desc
    ) = 1
),

with_crm as (
    select
        with_billing.*,
        crm_versions.account_id,
        crm_versions.account_name,
        crm_versions.segment,
        crm_versions.industry,
        crm_versions.region,
        crm_versions.country_code as crm_country_code,
        crm_versions.employee_band,
        crm_versions.customer_tier,
        crm_versions.is_deleted as is_crm_deleted
    from with_billing
    left join crm_versions
        on with_billing.customer_id = crm_versions.customer_id
        and crm_versions.modified_at <= with_billing.valid_from
    qualify row_number() over (
        partition by with_billing.customer_id, with_billing.valid_from
        order by crm_versions.modified_at desc nulls last, crm_versions.account_id
    ) = 1
),

customer_versions as (
    select
        {{ surrogate_key(['customer_id', timestamp_to_iso_string('valid_from')]) }} as customer_key,
        customer_id,
        version_number,
        valid_from,
        valid_to,
        valid_to is null as is_current,
        coalesce(account_id, billing_crm_account_id) as crm_account_id,
        customer_name,
        email,
        currency,
        coalesce(billing_country_code, crm_country_code) as country_code,
        account_name as crm_account_name,
        coalesce(segment, 'UNKNOWN') as segment,
        coalesce(region, 'UNKNOWN') as region,
        industry,
        employee_band,
        customer_tier,
        account_id is not null as has_crm_data,
        coalesce(is_crm_deleted, false) as is_crm_deleted,
        customer_created_at,
        false as is_unknown_member
    from with_crm
),

-- Target of point-in-time lookups that find no version (billing references to a customer
-- whose events were quarantined, or facts dated before the customer's first event).
unknown_member as (
    select
        {{ unknown_member_key() }} as customer_key,
        'UNKNOWN' as customer_id,
        0 as version_number,
        cast('1900-01-01 00:00:00' as timestamp) as valid_from,
        cast(null as timestamp) as valid_to,
        true as is_current,
        cast(null as varchar) as crm_account_id,
        cast(null as varchar) as customer_name,
        cast(null as varchar) as email,
        cast(null as varchar) as currency,
        cast(null as varchar) as country_code,
        cast(null as varchar) as crm_account_name,
        'UNKNOWN' as segment,
        'UNKNOWN' as region,
        cast(null as varchar) as industry,
        cast(null as varchar) as employee_band,
        cast(null as varchar) as customer_tier,
        false as has_crm_data,
        false as is_crm_deleted,
        cast(null as timestamp) as customer_created_at,
        true as is_unknown_member
)

select
    cast(customer_key as varchar) as customer_key,
    cast(customer_id as varchar) as customer_id,
    cast(version_number as integer) as version_number,
    cast(valid_from as timestamp) as valid_from,
    cast(valid_to as timestamp) as valid_to,
    cast(is_current as boolean) as is_current,
    cast(crm_account_id as varchar) as crm_account_id,
    cast(customer_name as varchar) as customer_name,
    cast(email as varchar) as email,
    cast(currency as varchar) as currency,
    cast(country_code as varchar) as country_code,
    cast(crm_account_name as varchar) as crm_account_name,
    cast(segment as varchar) as segment,
    cast(region as varchar) as region,
    cast(industry as varchar) as industry,
    cast(employee_band as varchar) as employee_band,
    cast(customer_tier as varchar) as customer_tier,
    cast(has_crm_data as boolean) as has_crm_data,
    cast(is_crm_deleted as boolean) as is_crm_deleted,
    cast(customer_created_at as timestamp) as customer_created_at,
    cast(is_unknown_member as boolean) as is_unknown_member
from customer_versions

union all

select
    cast(customer_key as varchar),
    cast(customer_id as varchar),
    cast(version_number as integer),
    cast(valid_from as timestamp),
    cast(valid_to as timestamp),
    cast(is_current as boolean),
    cast(crm_account_id as varchar),
    cast(customer_name as varchar),
    cast(email as varchar),
    cast(currency as varchar),
    cast(country_code as varchar),
    cast(crm_account_name as varchar),
    cast(segment as varchar),
    cast(region as varchar),
    cast(industry as varchar),
    cast(employee_band as varchar),
    cast(customer_tier as varchar),
    cast(has_crm_data as boolean),
    cast(is_crm_deleted as boolean),
    cast(customer_created_at as timestamp),
    cast(is_unknown_member as boolean)
from unknown_member
