-- Experiment: clustering depth, read-only. No clustering key is defined anywhere in this
-- project: automatic clustering is a serverless cost outside the resource monitor, and the
-- append-only, date-ordered loads already cluster by date naturally.
-- Run: snow sql -f snowflake/performance/08_clustering.sql -D env=DEV -D run_id=bench001
-- Enabling a key needs a written approval with the measured pruning gain (02_pruning.sql) and
-- the expected reclustering credits; it would look like this and is deliberately commented out:
--   ALTER TABLE BENCH.FACT_USAGE_UNSORTED CLUSTER BY (EVENT_DATE);
--   ... measure ..., then
--   ALTER TABLE BENCH.FACT_USAGE_UNSORTED DROP CLUSTERING KEY;
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:clustering:information';

-- average_depth close to 1 means good clustering for the expression; total_constant_partition_count
-- counts partitions that need no reclustering.
SELECT
    'FACT_USAGE by EVENT_DATE' AS subject,
    PARSE_JSON(SYSTEM$CLUSTERING_INFORMATION('BENCH.FACT_USAGE', '(EVENT_DATE)')) AS info
UNION ALL
SELECT
    'FACT_USAGE_UNSORTED by EVENT_DATE' AS subject,
    PARSE_JSON(SYSTEM$CLUSTERING_INFORMATION('BENCH.FACT_USAGE_UNSORTED', '(EVENT_DATE)')) AS info
UNION ALL
SELECT
    'FACT_USAGE by CUSTOMER_ID' AS subject,
    PARSE_JSON(SYSTEM$CLUSTERING_INFORMATION('BENCH.FACT_USAGE', '(CUSTOMER_ID)')) AS info;

-- Production tables, for reference (also read-only).
SELECT
    'CLEAN.BILLING_EVENTS by OCCURRED_AT::DATE' AS subject,
    PARSE_JSON(SYSTEM$CLUSTERING_INFORMATION('CLEAN.BILLING_EVENTS', '(OCCURRED_AT::DATE)')) AS info;

ALTER SESSION UNSET QUERY_TAG;
