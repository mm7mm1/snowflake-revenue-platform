-- Performance experiments, step 0: cost guard rails. Nothing here runs without an approval
-- reference: the template variable is required, so snow sql refuses to render the file without
-- -D approval=<ticket or name of the approver> (spec 3.4: benchmark warehouses only with
-- explicit approval).
-- Run: snow sql -f snowflake/performance/00_guardrails.sql -D env=DEV -D approval=<reference>
-- Guard rails:
--   * two warehouses only, XSMALL (default for every experiment) and SMALL (spilling comparison),
--     created suspended, auto-suspend 60 s, statement timeout 600 s, queue timeout 300 s;
--   * both assigned to SRP_<ENV>_RM, so benchmark credits count against the environment quota
--     (assignment needs ACCOUNTADMIN, as for the environment warehouses);
--   * the BENCH schema and both warehouses are dropped by 99_teardown.sql;
--   * expected spend at the default sizes is well below one credit (an estimate, not measured).
USE ROLE SRP_PROVISIONER;

CREATE WAREHOUSE IF NOT EXISTS SRP_<% env %>_BENCH_XS_WH
WAREHOUSE_SIZE = XSMALL
AUTO_SUSPEND = 60
AUTO_RESUME = TRUE
INITIALLY_SUSPENDED = TRUE
STATEMENT_TIMEOUT_IN_SECONDS = 600
STATEMENT_QUEUED_TIMEOUT_IN_SECONDS = 300
COMMENT = 'Benchmark warehouse (approval: <% approval %>). Dropped by snowflake/performance/99_teardown.sql.';

CREATE WAREHOUSE IF NOT EXISTS SRP_<% env %>_BENCH_S_WH
WAREHOUSE_SIZE = SMALL
AUTO_SUSPEND = 60
AUTO_RESUME = TRUE
INITIALLY_SUSPENDED = TRUE
STATEMENT_TIMEOUT_IN_SECONDS = 600
STATEMENT_QUEUED_TIMEOUT_IN_SECONDS = 300
COMMENT = 'Benchmark warehouse (approval: <% approval %>). Dropped by snowflake/performance/99_teardown.sql.';

-- OPERATE lets the experiments suspend the warehouse to empty its cache (06_warehouse_cache.sql).
GRANT USAGE, OPERATE, MONITOR ON WAREHOUSE SRP_<% env %>_BENCH_XS_WH TO ROLE SRP_<% env %>_OWNER;
GRANT USAGE, OPERATE, MONITOR ON WAREHOUSE SRP_<% env %>_BENCH_S_WH TO ROLE SRP_<% env %>_OWNER;

-- Administrator step (ACCOUNTADMIN), required before any experiment:
--   ALTER WAREHOUSE SRP_DEV_BENCH_XS_WH SET RESOURCE_MONITOR = SRP_DEV_RM;
--   ALTER WAREHOUSE SRP_DEV_BENCH_S_WH SET RESOURCE_MONITOR = SRP_DEV_RM;

USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE SCHEMA IF NOT EXISTS BENCH WITH MANAGED ACCESS
COMMENT = 'Disposable benchmark data. Dropped by snowflake/performance/99_teardown.sql.';

-- Results outlive the BENCH schema, so they are kept in OPS.
CREATE TABLE IF NOT EXISTS OPS.PERF_BENCHMARK_RESULTS (
    RUN_ID VARCHAR NOT NULL,
    EXPERIMENT VARCHAR NOT NULL,
    VARIANT VARCHAR NOT NULL,
    QUERY_ID VARCHAR NOT NULL,
    WAREHOUSE_NAME VARCHAR,
    WAREHOUSE_SIZE VARCHAR,
    START_TIME TIMESTAMP_LTZ,
    TOTAL_ELAPSED_MS NUMBER(38, 0),
    COMPILATION_MS NUMBER(38, 0),
    EXECUTION_MS NUMBER(38, 0),
    QUEUED_MS NUMBER(38, 0),
    BYTES_SCANNED NUMBER(38, 0),
    PCT_SCANNED_FROM_CACHE FLOAT,
    PARTITIONS_SCANNED NUMBER(38, 0),
    PARTITIONS_TOTAL NUMBER(38, 0),
    BYTES_SPILLED_LOCAL NUMBER(38, 0),
    BYTES_SPILLED_REMOTE NUMBER(38, 0),
    ROWS_PRODUCED NUMBER(38, 0),
    OPERATOR_STATS VARIANT,
    CAPTURED_AT TIMESTAMP_LTZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
    CONSTRAINT PK_PERF_BENCHMARK_RESULTS PRIMARY KEY (QUERY_ID) NOT ENFORCED
)
COMMENT = 'One row per benchmark query, captured by snowflake/performance/09_capture_results.sql.';

SHOW WAREHOUSES LIKE 'SRP\\_<% env %>\\_BENCH%';
