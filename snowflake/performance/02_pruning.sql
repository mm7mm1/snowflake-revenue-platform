-- Experiment: micro-partition pruning by date on naturally ordered versus shuffled data.
-- Run: snow sql -f snowflake/performance/02_pruning.sql -D env=DEV -D run_id=bench001
-- Compare PARTITIONS_SCANNED / PARTITIONS_TOTAL per variant (09_capture_results.sql).
-- The result cache is off so that every run really scans.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET USE_CACHED_RESULT = FALSE;

SELECT SYSTEM$CLUSTERING_INFORMATION('BENCH.FACT_USAGE', '(EVENT_DATE)') AS sorted_clustering;
SELECT SYSTEM$CLUSTERING_INFORMATION('BENCH.FACT_USAGE_UNSORTED', '(EVENT_DATE)') AS unsorted_clustering;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:pruning:sorted_one_week';
SELECT
    EVENT_NAME,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE
WHERE EVENT_DATE BETWEEN '2025-03-01' AND '2025-03-07'
GROUP BY EVENT_NAME;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:pruning:unsorted_one_week';
SELECT
    EVENT_NAME,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE_UNSORTED
WHERE EVENT_DATE BETWEEN '2025-03-01' AND '2025-03-07'
GROUP BY EVENT_NAME;

-- Hypothesis to measure: wrapping the column in TO_VARCHAR prunes worse than the plain range
-- predicate, because pruning works on the column's min/max metadata.
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:pruning:sorted_non_sargable';
SELECT
    EVENT_NAME,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE
WHERE TO_VARCHAR(EVENT_DATE, 'YYYY-MM-DD') BETWEEN '2025-03-01' AND '2025-03-07'
GROUP BY EVENT_NAME;

ALTER SESSION UNSET QUERY_TAG;
