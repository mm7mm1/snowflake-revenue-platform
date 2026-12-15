-- Experiment: result cache. The same query runs twice with the cache on (the second run should be
-- served from the result cache: no warehouse time, zero bytes scanned) and once with it off.
-- Run: snow sql -f snowflake/performance/05_result_cache.sql -D env=DEV -D run_id=bench001
-- The result cache is reused for 24 hours if the data and the query text are unchanged and the
-- role has the privileges; it does not apply to queries with non-deterministic functions.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;

ALTER SESSION SET USE_CACHED_RESULT = TRUE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:result_cache:first_run';
SELECT
    EVENT_DATE,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE >= '2025-06-01'
GROUP BY EVENT_DATE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:result_cache:second_run_cached';
SELECT
    EVENT_DATE,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE >= '2025-06-01'
GROUP BY EVENT_DATE;

ALTER SESSION SET USE_CACHED_RESULT = FALSE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:result_cache:cache_disabled';
SELECT
    EVENT_DATE,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE >= '2025-06-01'
GROUP BY EVENT_DATE;

ALTER SESSION UNSET QUERY_TAG;
