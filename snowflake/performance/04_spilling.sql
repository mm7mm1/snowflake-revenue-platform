-- Experiment: memory pressure and spilling, XSMALL versus SMALL. A window function over the full
-- fact table sorts every row; on XSMALL it is expected to spill to local storage.
-- Run: snow sql -f snowflake/performance/04_spilling.sql -D env=DEV -D run_id=bench001
-- Compare BYTES_SPILLED_LOCAL / REMOTE and EXECUTION_MS. SMALL costs 2 credits per hour versus
-- 1 for XSMALL: it is cheaper only if it runs in less than half the time.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET USE_CACHED_RESULT = FALSE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:spilling:xsmall';
SELECT
    COUNT(*) AS sessions_started,
    AVG(gap_seconds) AS avg_gap_seconds
FROM (
    SELECT DATEDIFF(SECOND, LAG(EVENT_TS) OVER (PARTITION BY CUSTOMER_ID ORDER BY EVENT_TS), EVENT_TS) AS gap_seconds
    FROM BENCH.FACT_USAGE
)
WHERE gap_seconds IS NULL OR gap_seconds > 1800;

USE WAREHOUSE SRP_<% env %>_BENCH_S_WH;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:spilling:small';
SELECT
    COUNT(*) AS sessions_started,
    AVG(gap_seconds) AS avg_gap_seconds
FROM (
    SELECT DATEDIFF(SECOND, LAG(EVENT_TS) OVER (PARTITION BY CUSTOMER_ID ORDER BY EVENT_TS), EVENT_TS) AS gap_seconds
    FROM BENCH.FACT_USAGE
)
WHERE gap_seconds IS NULL OR gap_seconds > 1800;

-- Back to the default size and stop the SMALL warehouse right away.
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER WAREHOUSE SRP_<% env %>_BENCH_S_WH SUSPEND;
ALTER SESSION UNSET QUERY_TAG;
