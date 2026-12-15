-- Freshness per source against the targets in docs/slo.md.
-- Run: snow sql -f snowflake/monitoring/freshness_by_source.sql -D env=DEV
-- Two views of freshness: the pipeline's own audit (OPS, written in the same transaction as the
-- data) and Snowflake's load history (COPY_HISTORY, 14 days, includes Snowpipe loads).
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:freshness';

WITH targets AS (
    SELECT
        COLUMN1 AS source,
        COLUMN2 AS max_lag_minutes
    FROM VALUES ('billing', 150), ('usage', 45), ('crm', 1560), ('fx', 1560)
),

last_load AS (
    SELECT
        SOURCE,
        MAX(IFF(STATUS IN ('SUCCEEDED', 'PARTIAL'), FINISHED_AT, NULL)) AS last_successful_load,
        MAX_BY(STATUS, STARTED_AT) AS last_load_status
    FROM OPS.INGESTION_BATCHES
    GROUP BY SOURCE
),

last_cdc AS (
    SELECT
        SOURCE,
        MAX(IFF(STATUS = 'SUCCEEDED', FINISHED_AT, NULL)) AS last_successful_cdc
    FROM OPS.CDC_RUNS
    GROUP BY SOURCE
),

clean_data AS (
    SELECT
        'billing' AS source,
        MAX(_INGESTED_AT) AS newest_ingested_at,
        MAX(OCCURRED_AT) AS newest_event_at
    FROM CLEAN.BILLING_EVENTS
    UNION ALL
    SELECT
        'usage' AS source,
        MAX(_INGESTED_AT) AS newest_ingested_at,
        MAX(OCCURRED_AT) AS newest_event_at
    FROM CLEAN.PRODUCT_USAGE_EVENTS
)

SELECT
    t.source,
    l.last_load_status,
    l.last_successful_load,
    c.last_successful_cdc,
    d.newest_ingested_at,
    d.newest_event_at,
    -- Event sources are fresh when CLEAN has new data; reference sources when RAW was loaded.
    DATEDIFF(MINUTE, COALESCE(d.newest_ingested_at, l.last_successful_load), CURRENT_TIMESTAMP()) AS lag_minutes,
    t.max_lag_minutes,
    COALESCE(lag_minutes <= t.max_lag_minutes, FALSE) AS within_slo
FROM targets AS t
LEFT JOIN last_load AS l ON t.source = l.SOURCE
LEFT JOIN last_cdc AS c ON t.source = c.SOURCE
LEFT JOIN clean_data AS d ON t.source = d.source
ORDER BY t.source;

-- Load history straight from Snowflake (independent of the procedures' audit rows).
WITH history AS (
    SELECT
        'billing' AS source,
        h.*
    FROM
        TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
            TABLE_NAME => 'RAW.BILLING_EVENTS', START_TIME => DATEADD(DAY, -14, CURRENT_TIMESTAMP())
        )) AS h
    UNION ALL
    SELECT
        'usage' AS source,
        h.*
    FROM
        TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
            TABLE_NAME => 'RAW.PRODUCT_USAGE_EVENTS', START_TIME => DATEADD(DAY, -14, CURRENT_TIMESTAMP())
        )) AS h
    UNION ALL
    SELECT
        'crm' AS source,
        h.*
    FROM
        TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
            TABLE_NAME => 'RAW.CRM_ACCOUNTS', START_TIME => DATEADD(DAY, -14, CURRENT_TIMESTAMP())
        )) AS h
    UNION ALL
    SELECT
        'fx' AS source,
        h.*
    FROM
        TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
            TABLE_NAME => 'RAW.FX_RATES', START_TIME => DATEADD(DAY, -14, CURRENT_TIMESTAMP())
        )) AS h
)

SELECT
    source,
    MAX(IFF(STATUS = 'Loaded', LAST_LOAD_TIME, NULL)) AS last_file_loaded_at,
    COUNT_IF(STATUS = 'Loaded') AS files_loaded_14d,
    COUNT_IF(STATUS <> 'Loaded') AS files_not_loaded_14d,
    SUM(ROW_COUNT) AS rows_loaded_14d,
    COUNT_IF(PIPE_NAME IS NOT NULL) AS files_via_snowpipe_14d
FROM history
GROUP BY source
ORDER BY source;
