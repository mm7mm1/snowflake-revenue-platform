-- Performance experiments, step 1: deterministic synthetic dataset in the BENCH schema.
-- Run: snow sql -f snowflake/performance/01_bench_dataset.sql -D env=DEV -D seed=42
--        -D bench_customers=30000 -D bench_days=730 -D bench_usage_rows=20000000
-- Every attribute is HASH(seed, row number, column), so the same parameters give the same data
-- on every run (HASH is deterministic but not guaranteed stable across Snowflake releases).
-- ROW_NUMBER over SEQ8 avoids the gaps SEQ functions may have.
-- FACT_USAGE is written in EVENT_DATE order (natural clustering, as append-only loads produce);
-- FACT_USAGE_UNSORTED holds the same rows in hash order, the worst case for date pruning.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET STATEMENT_TIMEOUT_IN_SECONDS = 600;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:dataset';

CREATE OR REPLACE TABLE BENCH.DIM_CUSTOMER AS
WITH g AS (
    SELECT ROW_NUMBER() OVER (ORDER BY SEQ8()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => <% bench_customers %>))
)

SELECT
    n AS customer_id,
    DECODE(MOD(ABS(HASH(<% seed %>, n, 'region')), 4), 0, 'NA', 1, 'EMEA', 2, 'APAC', 'LATAM') AS region,
    DECODE(MOD(ABS(HASH(<% seed %>, n, 'segment')), 3), 0, 'SMB', 1, 'MID_MARKET', 'ENTERPRISE') AS segment,
    DATEADD(DAY, MOD(ABS(HASH(<% seed %>, n, 'signup')), <% bench_days %>), '2024-01-01'::DATE) AS signup_date
FROM g;

CREATE OR REPLACE TABLE BENCH.FACT_USAGE AS
WITH g AS (
    SELECT ROW_NUMBER() OVER (ORDER BY SEQ8()) AS n
    FROM TABLE(GENERATOR(ROWCOUNT => <% bench_usage_rows %>))
)

SELECT
    n AS event_id,
    1 + MOD(ABS(HASH(<% seed %>, n, 'customer')), <% bench_customers %>) AS customer_id,
    DATEADD(DAY, FLOOR((n - 1) * <% bench_days %> / <% bench_usage_rows %>), '2024-01-01'::DATE) AS event_date,
    DATEADD(
        SECOND,
        MOD(ABS(HASH(<% seed %>, n, 'second')), 86400),
        DATEADD(DAY, FLOOR((n - 1) * <% bench_days %> / <% bench_usage_rows %>), '2024-01-01'::TIMESTAMP_NTZ)
    ) AS event_ts,
    DECODE(
        MOD(ABS(HASH(<% seed %>, n, 'name')), 5),
        0, 'login', 1, 'dashboard_viewed', 2, 'report_created', 3, 'export_run', 'api_call'
    ) AS event_name,
    MOD(ABS(HASH(<% seed %>, n, 'duration')), 5000) AS duration_ms
FROM g
ORDER BY event_date;

CREATE OR REPLACE TABLE BENCH.FACT_USAGE_UNSORTED AS
SELECT *
FROM BENCH.FACT_USAGE
ORDER BY HASH(<% seed %>, event_id);

SELECT
    (SELECT COUNT(*) FROM BENCH.DIM_CUSTOMER) AS customers,
    (SELECT COUNT(*) FROM BENCH.FACT_USAGE) AS usage_rows,
    (SELECT HASH_AGG(*) FROM BENCH.FACT_USAGE) AS usage_fingerprint,
    (SELECT MIN(event_date) FROM BENCH.FACT_USAGE) AS first_date,
    (SELECT MAX(event_date) FROM BENCH.FACT_USAGE) AS last_date;
