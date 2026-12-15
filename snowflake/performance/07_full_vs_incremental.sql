-- Experiment: full rebuild versus incremental merge of a daily aggregate, the same trade-off as
-- the dbt incremental models (spec 4.1). The incremental variant appends one new day and
-- re-merges a 3-day lookback window, which absorbs late-arriving rows.
-- Run: snow sql -f snowflake/performance/07_full_vs_incremental.sql -D env=DEV -D run_id=bench001
-- For the real dbt models the timings come from OPS.DBT_RUN_RESULTS (query at the end): run
-- "dbt build --full-refresh" once and a normal "dbt build" once, then compare per model.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET USE_CACHED_RESULT = FALSE;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:refresh:full_rebuild';
CREATE OR REPLACE TABLE BENCH.DAILY_USAGE AS
SELECT
    EVENT_DATE,
    CUSTOMER_ID,
    COUNT(*) AS events,
    SUM(DURATION_MS) AS duration_ms
FROM BENCH.FACT_USAGE
GROUP BY EVENT_DATE, CUSTOMER_ID;

-- One new day of events, deterministic like the base data.
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:refresh:append_new_day';
INSERT INTO BENCH.FACT_USAGE (EVENT_ID, CUSTOMER_ID, EVENT_DATE, EVENT_TS, EVENT_NAME, DURATION_MS)
WITH last_day AS (
    SELECT
        MAX(EVENT_ID) AS max_id,
        MAX(EVENT_DATE) AS max_date
    FROM BENCH.FACT_USAGE
)

SELECT
    l.max_id + g.n AS event_id,
    1 + MOD(ABS(HASH(<% seed %>, l.max_id + g.n, 'customer')), <% bench_customers %>) AS customer_id,
    DATEADD(DAY, 1, l.max_date) AS event_date,
    DATEADD(SECOND, MOD(ABS(HASH(<% seed %>, l.max_id + g.n, 'second')), 86400), DATEADD(DAY, 1, l.max_date))
        AS event_ts,
    'api_call' AS event_name,
    MOD(ABS(HASH(<% seed %>, l.max_id + g.n, 'duration')), 5000) AS duration_ms
FROM (
    SELECT ROW_NUMBER() OVER (ORDER BY SEQ8()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => 30000))
) AS g
CROSS JOIN last_day AS l;

ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:<% run_id %>:refresh:incremental_merge';
MERGE INTO BENCH.DAILY_USAGE AS tgt
USING (
    SELECT
        f.EVENT_DATE,
        f.CUSTOMER_ID,
        COUNT(*) AS events,
        SUM(f.DURATION_MS) AS duration_ms
    FROM BENCH.FACT_USAGE AS f
    WHERE f.EVENT_DATE >= (SELECT DATEADD(DAY, -3, MAX(m.EVENT_DATE)) FROM BENCH.FACT_USAGE AS m)
    GROUP BY f.EVENT_DATE, f.CUSTOMER_ID
) AS src
    ON tgt.EVENT_DATE = src.EVENT_DATE AND tgt.CUSTOMER_ID = src.CUSTOMER_ID
WHEN MATCHED THEN UPDATE SET tgt.events = src.events, tgt.duration_ms = src.duration_ms
WHEN NOT MATCHED THEN INSERT (EVENT_DATE, CUSTOMER_ID, EVENTS, DURATION_MS) VALUES (
    src.EVENT_DATE, src.CUSTOMER_ID, src.events, src.duration_ms
);

ALTER SESSION UNSET QUERY_TAG;

-- dbt model timings per invocation (record which invocation was --full-refresh).
SELECT
    NODE_NAME,
    INVOCATION_ID,
    RUN_STARTED_AT,
    COMMAND,
    STATUS,
    EXECUTION_TIME_S,
    ROWS_AFFECTED
FROM OPS.DBT_RUN_RESULTS
WHERE RESOURCE_TYPE = 'model' AND RUN_STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())::TIMESTAMP_NTZ
ORDER BY NODE_NAME ASC, RUN_STARTED_AT DESC;
