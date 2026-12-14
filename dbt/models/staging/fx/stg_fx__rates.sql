with typed as (
    select
        cast(trim(rate_date) as date) as rate_date,
        upper(trim(currency)) as currency,
        cast(trim(rate_to_usd) as decimal(38, 10)) as rate_to_usd,
        {{ parse_iso_timestamp('trim(published_at)') }} as published_at,
        _source_file,
        {{ to_utc_timestamp('_ingested_at') }} as _ingested_at
    from {{ source('raw', 'fx_rates') }}
)

-- A restatement republishes a rate_date with a later published_at; the latest wins.
select *
from typed
qualify row_number() over (
    partition by currency, rate_date
    order by published_at desc, _ingested_at desc, _source_file desc
) = 1
