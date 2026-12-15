-- Performance experiments: teardown. Drops the BENCH schema and both benchmark warehouses;
-- OPS.PERF_BENCHMARK_RESULTS is kept.
-- Run: snow sql -f snowflake/performance/99_teardown.sql -D env=DEV
USE ROLE SRP_<% env %>_OWNER;
DROP SCHEMA IF EXISTS SRP_<% env %>.BENCH;

USE ROLE SRP_PROVISIONER;
DROP WAREHOUSE IF EXISTS SRP_<% env %>_BENCH_XS_WH;
DROP WAREHOUSE IF EXISTS SRP_<% env %>_BENCH_S_WH;

SHOW WAREHOUSES LIKE 'SRP\\_<% env %>\\_BENCH%';
