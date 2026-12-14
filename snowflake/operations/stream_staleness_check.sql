-- Stream staleness detection. A stream becomes stale when its offset falls outside the
-- source table's retention; for tables with retention below 14 days Snowflake extends it up to
-- MAX_DATA_EXTENSION_TIME_IN_DAYS (default 14) for unconsumed streams, on every edition.
-- STALE_AFTER = last consumption + max(retention, extension). The hourly billing CDC consumes
-- its stream every run (even when empty), so it should never approach STALE_AFTER while the
-- graph runs; the triggered usage task only runs when data arrives, and an empty
-- SYSTEM$STREAM_HAS_DATA check also prevents staleness.
-- Run: snow sql -f snowflake/operations/stream_staleness_check.sql -D env=DEV
-- Runbook: docs/runbooks/stale-stream.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

SHOW STREAMS IN SCHEMA OPS;

SELECT
    "name" AS stream_name,
    "table_name",
    "mode",
    "stale",
    "stale_after",
    DATEDIFF(HOUR, CURRENT_TIMESTAMP(), "stale_after") AS hours_until_stale,
    CASE
        WHEN "stale" = 'true' THEN 'STALE: follow snowflake/operations/stream_recovery.sql'
        WHEN "stale_after" < DATEADD(DAY, 3, CURRENT_TIMESTAMP()) THEN 'WARN: consume or recreate within 3 days'
        ELSE 'OK'
    END AS status
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY "stale_after";

-- Last committed consumption per source according to the CDC audit.
SELECT
    SOURCE,
    MAX(FINISHED_AT) AS last_successful_cdc,
    DATEDIFF(HOUR, MAX(FINISHED_AT), CURRENT_TIMESTAMP()) AS hours_since
FROM OPS.CDC_RUNS
WHERE STATUS = 'SUCCEEDED'
GROUP BY SOURCE;

-- Pending rows (a SELECT does not move the offset).
SELECT
    'billing' AS source,
    COUNT(*) AS pending_rows
FROM OPS.STRM_RAW_BILLING_EVENTS
UNION ALL
SELECT
    'usage' AS source,
    COUNT(*) AS pending_rows
FROM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS;
