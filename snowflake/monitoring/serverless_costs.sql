-- Serverless and other non-warehouse costs. None of these are capped by the resource monitor;
-- only budgets (notification, optional procedure call) can watch them.
-- Run: snow sql -f snowflake/monitoring/serverless_costs.sql -D env=DEV -D credit_price_usd=3.00
-- Expected in this project: Snowpipe only when the optional pipe is deployed; serverless tasks
-- and automatic clustering should be zero (tasks use the ingest warehouse, clustering is off).
-- Dynamic table refreshes run on the dynamic table's own warehouse, so their credits appear in
-- warehouse_metering.sql; the refresh history below explains them.
-- ACCOUNT_USAGE views lag by up to 3 hours (QUERY_ATTRIBUTION_HISTORY up to 8 hours) and need a
-- role with the SNOWFLAKE database role USAGE_VIEWER, which an administrator grants once:
--   GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE SRP_<ENV>_ENGINEER;
-- The views are account-wide; every query filters on the SRP_<ENV>_ prefix.
-- The Snowpipe query joins ACCOUNT_USAGE.PIPES, which USAGE_VIEWER does not cover (it needs
-- SNOWFLAKE.OBJECT_VIEWER); without it that query fails and the others still run. The dynamic
-- table refresh history shows only dynamic tables the role owns or can MONITOR, so run that
-- part as SRP_<ENV>_TRANSFORMER (owner) if ENGINEER sees no rows (privilege not verified).
-- https://docs.snowflake.com/en/sql-reference/snowflake-db-roles
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:cost';

-- Snowpipe: billed per GB (uncompressed size for JSON/CSV), not per warehouse second.
-- PIPE_USAGE_HISTORY has no database column; PIPES (by PIPE_ID) gives the database.
SELECT
    DATE_TRUNC(DAY, h.START_TIME)::DATE AS usage_date,
    p.PIPE_CATALOG || '.' || p.PIPE_SCHEMA || '.' || p.PIPE_NAME AS pipe_name,
    SUM(h.FILES_INSERTED) AS files,
    ROUND(SUM(h.BYTES_INSERTED) / POWER(1024, 3), 4) AS gb_inserted,
    ROUND(SUM(h.BYTES_BILLED) / POWER(1024, 3), 4) AS gb_billed,
    ROUND(SUM(h.CREDITS_USED), 5) AS credits,
    ROUND(SUM(h.CREDITS_USED) * <% credit_price_usd %>, 4) AS est_cost_usd
FROM SNOWFLAKE.ACCOUNT_USAGE.PIPE_USAGE_HISTORY AS h
INNER JOIN SNOWFLAKE.ACCOUNT_USAGE.PIPES AS p ON h.PIPE_ID = p.PIPE_ID
WHERE
    p.PIPE_CATALOG = 'SRP_<% env %>'
    AND h.START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
GROUP BY DATE_TRUNC(DAY, h.START_TIME)::DATE, p.PIPE_CATALOG || '.' || p.PIPE_SCHEMA || '.' || p.PIPE_NAME
ORDER BY usage_date DESC;

SELECT
    DATE_TRUNC(DAY, START_TIME)::DATE AS usage_date,
    DATABASE_NAME || '.' || SCHEMA_NAME || '.' || TASK_NAME AS task_name,
    ROUND(SUM(CREDITS_USED), 5) AS credits
FROM SNOWFLAKE.ACCOUNT_USAGE.SERVERLESS_TASK_HISTORY
WHERE DATABASE_NAME = 'SRP_<% env %>' AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
GROUP BY DATE_TRUNC(DAY, START_TIME)::DATE, DATABASE_NAME || '.' || SCHEMA_NAME || '.' || TASK_NAME
ORDER BY usage_date DESC;

SELECT
    DATE_TRUNC(DAY, START_TIME)::DATE AS usage_date,
    TABLE_NAME,
    ROUND(SUM(CREDITS_USED), 5) AS credits
FROM SNOWFLAKE.ACCOUNT_USAGE.AUTOMATIC_CLUSTERING_HISTORY
WHERE DATABASE_NAME = 'SRP_<% env %>' AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
GROUP BY DATE_TRUNC(DAY, START_TIME)::DATE, TABLE_NAME
ORDER BY usage_date DESC;

-- Account-wide credits by service type (not filterable by database): shows whether any
-- serverless feature outside this project is consuming credits.
SELECT
    SERVICE_TYPE,
    ROUND(SUM(CREDITS_USED), 4) AS credits,
    ROUND(SUM(CREDITS_BILLED), 4) AS credits_billed
FROM SNOWFLAKE.ACCOUNT_USAGE.METERING_DAILY_HISTORY
WHERE USAGE_DATE >= DATEADD(DAY, -30, CURRENT_DATE())
GROUP BY SERVICE_TYPE
ORDER BY credits DESC;

-- Dynamic table refreshes (dbt mart_dunning_queue): count, duration, refresh action.
SELECT
    NAME,
    REFRESH_ACTION,
    STATE,
    COUNT(*) AS refreshes,
    ROUND(AVG(DATEDIFF(MILLISECOND, REFRESH_START_TIME, REFRESH_END_TIME)) / 1000, 1) AS avg_seconds
FROM
    TABLE(INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY(
        NAME_PREFIX => 'SRP_<% env %>.MARTS', RESULT_LIMIT => 1000
    ))
GROUP BY NAME, REFRESH_ACTION, STATE
ORDER BY refreshes DESC;
