-- Completeness of loading: files present in the landing stage versus files recorded as loaded.
-- Run: snow sql -f snowflake/monitoring/files_landed_vs_loaded.sql -D env=DEV
-- The stage directory table is refreshed first (the load procedure refreshes only the subpath it
-- loads). A landed file without a LOADED audit row and older than one schedule interval is
-- either corrupt (LOAD_FAILED in FILE_LOAD_AUDIT), outside the processed dates, or missed.
-- Usage files loaded by Snowpipe have no FILE_LOAD_AUDIT row; COPY_HISTORY is used for them.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:completeness';

ALTER STAGE RAW.LANDING_STAGE REFRESH;

WITH landed AS (
    SELECT
        RELATIVE_PATH,
        LAST_MODIFIED,
        SIZE,
        CASE
            WHEN STARTSWITH(RELATIVE_PATH, 'billing/events/') THEN 'billing'
            WHEN STARTSWITH(RELATIVE_PATH, 'product/usage/') THEN 'usage'
            WHEN STARTSWITH(RELATIVE_PATH, 'crm/accounts/') THEN 'crm'
            WHEN STARTSWITH(RELATIVE_PATH, 'fx/rates/') THEN 'fx'
        END AS source
    FROM DIRECTORY(@RAW.LANDING_STAGE)
    WHERE LAST_MODIFIED >= DATEADD(DAY, -3, CURRENT_TIMESTAMP())
),

audited AS (
    SELECT
        FILE_NAME,
        MAX(IFF(STATUS = 'LOADED', LOGGED_AT, NULL)) AS loaded_at,
        MAX_BY(STATUS, LOGGED_AT) AS last_status
    FROM OPS.FILE_LOAD_AUDIT
    GROUP BY FILE_NAME
),

piped AS (
    SELECT
        FILE_NAME,
        MAX(IFF(STATUS = 'Loaded', LAST_LOAD_TIME, NULL)) AS loaded_at
    FROM
        TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
            TABLE_NAME => 'RAW.PRODUCT_USAGE_EVENTS', START_TIME => DATEADD(DAY, -4, CURRENT_TIMESTAMP())
        ))
    GROUP BY FILE_NAME
)

SELECT
    l.source,
    COUNT(*) AS files_landed_3d,
    COUNT(COALESCE(a.loaded_at, p.loaded_at)) AS files_loaded,
    COUNT_IF(a.last_status = 'LOAD_FAILED' AND a.loaded_at IS NULL) AS files_failed,
    COUNT_IF(
        COALESCE(a.loaded_at, p.loaded_at) IS NULL
        AND l.LAST_MODIFIED < DATEADD(HOUR, -2, CURRENT_TIMESTAMP())
    ) AS files_missing_older_than_2h
FROM landed AS l
-- Audit and COPY_HISTORY store the path with the stage prefix; the directory table stores it
-- relative to the stage URL.
LEFT JOIN audited AS a ON ENDSWITH(a.FILE_NAME, l.RELATIVE_PATH)
LEFT JOIN piped AS p ON ENDSWITH(p.FILE_NAME, l.RELATIVE_PATH)
GROUP BY l.source
ORDER BY l.source;
