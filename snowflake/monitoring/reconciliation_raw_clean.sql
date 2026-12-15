-- Reconciliation RAW -> CLEAN per event source (docs/slo.md, correctness).
-- Run: snow sql -f snowflake/monitoring/reconciliation_raw_clean.sql -D env=DEV
-- Every distinct EVENT_ID that parses in RAW must be in CLEAN, or have only quarantined copies,
-- or still wait in the stream. A non-zero UNEXPLAINED_IDS is a reconciliation failure
-- (docs/runbooks/reconciliation-failure.md). Reading a stream with SELECT does not consume it.
-- Cost: full scans of RAW; run daily at most.
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:reconciliation';

WITH raw_ids AS (
    SELECT DISTINCT
        'billing' AS source,
        TRY_PARSE_JSON(RAW_LINE):event_id::VARCHAR AS event_id
    FROM RAW.BILLING_EVENTS
    UNION ALL
    SELECT DISTINCT
        'usage' AS source,
        TRY_PARSE_JSON(RAW_LINE):event_id::VARCHAR AS event_id
    FROM RAW.PRODUCT_USAGE_EVENTS
),

clean_ids AS (
    SELECT
        'billing' AS source,
        EVENT_ID
    FROM CLEAN.BILLING_EVENTS
    UNION ALL
    SELECT
        'usage' AS source,
        EVENT_ID
    FROM CLEAN.PRODUCT_USAGE_EVENTS
),

clean_counts AS (
    SELECT
        source,
        COUNT(*) AS clean_rows
    FROM clean_ids
    GROUP BY source
),

quarantined_ids AS (
    SELECT DISTINCT
        'billing' AS source,
        EVENT_ID
    FROM QUARANTINE.BILLING_EVENTS_REJECTED
    WHERE EVENT_ID IS NOT NULL
    UNION ALL
    SELECT DISTINCT
        'usage' AS source,
        EVENT_ID
    FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
    WHERE EVENT_ID IS NOT NULL
),

pending_ids AS (
    SELECT DISTINCT
        'billing' AS source,
        TRY_PARSE_JSON(RAW_LINE):event_id::VARCHAR AS event_id
    FROM OPS.STRM_RAW_BILLING_EVENTS
    UNION ALL
    SELECT DISTINCT
        'usage' AS source,
        TRY_PARSE_JSON(RAW_LINE):event_id::VARCHAR AS event_id
    FROM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS
)

SELECT
    r.source,
    COUNT(*) AS raw_distinct_ids,
    COUNT(c.event_id) AS in_clean,
    COUNT_IF(c.event_id IS NULL AND q.event_id IS NOT NULL) AS quarantined_only,
    COUNT_IF(c.event_id IS NULL AND q.event_id IS NULL AND p.event_id IS NOT NULL) AS pending_in_stream,
    COUNT_IF(c.event_id IS NULL AND q.event_id IS NULL AND p.event_id IS NULL) AS unexplained_ids,
    ANY_VALUE(cc.clean_rows) - COUNT(c.event_id) AS clean_ids_missing_in_raw
FROM raw_ids AS r
LEFT JOIN clean_ids AS c ON r.source = c.source AND r.event_id = c.event_id
LEFT JOIN quarantined_ids AS q ON r.source = q.source AND r.event_id = q.event_id
LEFT JOIN pending_ids AS p ON r.source = p.source AND r.event_id = p.event_id
LEFT JOIN clean_counts AS cc ON r.source = cc.source
WHERE r.event_id IS NOT NULL
GROUP BY r.source
ORDER BY r.source;
