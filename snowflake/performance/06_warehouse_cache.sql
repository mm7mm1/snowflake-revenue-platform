-- Experiment: warehouse (local disk) cache, cold versus warm. Suspending the warehouse drops its
-- cache; the second run on the resumed warehouse reads from it (PCT_SCANNED_FROM_CACHE).
-- Run: snow sql -f snowflake/performance/06_warehouse_cache.sql -D env=DEV -D run_id=bench001
-- This is why AUTO_SUSPEND = 60 s trades cache warmth for cost; for these warehouses, cost wins.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET USE_CACHED_RESULT = FALSE;

-- Suspend fails when the warehouse is already suspended; either state means a cold cache.
EXECUTE IMMEDIATE $$
BEGIN
    ALTER WAREHOUSE SRP_<% env %>_BENCH_XS_WH SUSPEND;
    RETURN 'suspended';
EXCEPTION
    WHEN OTHER THEN
        RETURN 'already suspended: ' || SQLERRM;
END;
$$;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:warehouse_cache:cold';
SELECT
    CUSTOMER_ID,
    SUM(DURATION_MS) AS total_duration_ms
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE BETWEEN '2025-01-01' AND '2025-03-31'
GROUP BY CUSTOMER_ID
ORDER BY total_duration_ms DESC
LIMIT 10;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:warehouse_cache:warm';
SELECT
    CUSTOMER_ID,
    SUM(DURATION_MS) AS total_duration_ms
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE BETWEEN '2025-01-01' AND '2025-03-31'
GROUP BY CUSTOMER_ID
ORDER BY total_duration_ms DESC
LIMIT 10;

ALTER SESSION UNSET QUERY_TAG;
