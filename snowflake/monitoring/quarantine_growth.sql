-- Quarantine growth and rate per source and error code. Runbook: docs/runbooks/quarantine-spike.md
-- Run: snow sql -f snowflake/monitoring/quarantine_growth.sql -D env=DEV
-- The rate (quarantined / read) is the signal; absolute counts grow with volume. A spike is a
-- day whose rate exceeds 3 times its trailing 7-day average and 1 % absolute.
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:quarantine';

WITH daily AS (
    SELECT
        SOURCE,
        DATE_TRUNC(DAY, STARTED_AT)::DATE AS run_date,
        SUM(ROWS_READ) AS rows_read,
        SUM(ROWS_QUARANTINED) AS rows_quarantined
    FROM OPS.CDC_RUNS
    WHERE STATUS = 'SUCCEEDED' AND STARTED_AT >= DATEADD(DAY, -37, CURRENT_TIMESTAMP())
    GROUP BY SOURCE, DATE_TRUNC(DAY, STARTED_AT)::DATE
),

rated AS (
    SELECT
        SOURCE,
        run_date,
        rows_read,
        rows_quarantined,
        rows_quarantined / NULLIF(rows_read, 0) AS quarantine_rate,
        AVG(rows_quarantined / NULLIF(rows_read, 0)) OVER (
            PARTITION BY SOURCE ORDER BY run_date ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING
        ) AS trailing_7d_rate
    FROM daily
)

SELECT
    SOURCE,
    run_date,
    rows_read,
    rows_quarantined,
    ROUND(quarantine_rate, 5) AS quarantine_rate,
    ROUND(trailing_7d_rate, 5) AS trailing_7d_rate,
    COALESCE(quarantine_rate > 0.01 AND quarantine_rate > 3 * COALESCE(trailing_7d_rate, 0), FALSE) AS spike
FROM rated
WHERE run_date >= DATEADD(DAY, -30, CURRENT_DATE())
ORDER BY SOURCE ASC, run_date DESC;

-- Unresolved quarantine by cause (what a replay or a fix would address).
WITH unresolved AS (
    SELECT
        'billing' AS source,
        ERROR_CODE,
        ERROR_DETAIL,
        QUARANTINED_AT,
        _SOURCE_FILE
    FROM QUARANTINE.BILLING_EVENTS_REJECTED
    WHERE RESOLVED_AT IS NULL
    UNION ALL
    SELECT
        'usage' AS source,
        ERROR_CODE,
        ERROR_DETAIL,
        QUARANTINED_AT,
        _SOURCE_FILE
    FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
    WHERE RESOLVED_AT IS NULL
)

SELECT
    source,
    ERROR_CODE,
    LEFT(ERROR_DETAIL, 120) AS error_detail,
    COUNT(*) AS lines,
    COUNT(DISTINCT _SOURCE_FILE) AS files,
    MIN(QUARANTINED_AT) AS first_seen,
    MAX(QUARANTINED_AT) AS last_seen
FROM unresolved
GROUP BY source, ERROR_CODE, LEFT(ERROR_DETAIL, 120)
ORDER BY lines DESC
LIMIT 50;
