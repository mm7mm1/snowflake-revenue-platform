-- Experiment: join efficiency. (a) join then aggregate versus aggregate then join; (b) a join
-- on a non-unique key, which multiplies rows (visible as output rows of the join operator in
-- GET_QUERY_OPERATOR_STATS); (c) the dimension filter pushed into the join.
-- Run: snow sql -f snowflake/performance/03_join_efficiency.sql -D env=DEV -D run_id=bench001
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET USE_CACHED_RESULT = FALSE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:join:join_then_aggregate';
SELECT
    c.REGION,
    COUNT(*) AS events
FROM BENCH.FACT_USAGE AS f
INNER JOIN BENCH.DIM_CUSTOMER AS c ON f.CUSTOMER_ID = c.CUSTOMER_ID
GROUP BY c.REGION;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:join:aggregate_then_join';
WITH per_customer AS (
    SELECT
        CUSTOMER_ID,
        COUNT(*) AS events
    FROM BENCH.FACT_USAGE
    GROUP BY CUSTOMER_ID
)

SELECT
    c.REGION,
    SUM(p.events) AS events
FROM per_customer AS p
INNER JOIN BENCH.DIM_CUSTOMER AS c ON p.CUSTOMER_ID = c.CUSTOMER_ID
GROUP BY c.REGION;

-- Non-unique key: the dimension is joined on SEGMENT (3 values), an accidental fan-out.
-- Bounded to one day so that the experiment stays cheap.
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:join:fan_out_non_unique_key';
SELECT COUNT(*) AS joined_rows
FROM (
    SELECT
        f.EVENT_ID,
        c.SEGMENT
    FROM BENCH.FACT_USAGE AS f
    INNER JOIN BENCH.DIM_CUSTOMER AS c
        ON DECODE(MOD(f.CUSTOMER_ID, 3), 0, 'SMB', 1, 'MID_MARKET', 'ENTERPRISE') = c.SEGMENT
    WHERE f.EVENT_DATE = '2025-03-01'
);

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:join:filtered_dimension';
SELECT COUNT(*) AS emea_events
FROM BENCH.FACT_USAGE AS f
INNER JOIN BENCH.DIM_CUSTOMER AS c ON f.CUSTOMER_ID = c.CUSTOMER_ID
WHERE c.REGION = 'EMEA';

ALTER SESSION UNSET QUERY_TAG;
