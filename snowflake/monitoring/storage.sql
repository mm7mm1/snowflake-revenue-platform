-- Storage per table including Time Travel, Fail-safe and clone-retained bytes.
-- Run: snow sql -f snowflake/monitoring/storage.sql -D env=DEV
-- RAW is append-only and kept forever (it is the replay source), so it dominates long-term.
-- Fail-safe (7 days, permanent tables only) cannot be switched off; transient tables (CDC
-- buffers) have none. Recovery lab and benchmark databases show up here until dropped.
-- ACCOUNT_USAGE views lag by up to 3 hours (QUERY_ATTRIBUTION_HISTORY up to 8 hours) and need a
-- role with the SNOWFLAKE database role USAGE_VIEWER, which an administrator grants once:
--   GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE SRP_<ENV>_ENGINEER;
-- The views are account-wide; every query filters on the SRP_<ENV>_ prefix.
USE ROLE SRP_<% env %>_ENGINEER;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:storage';

SELECT
    TABLE_CATALOG,
    TABLE_SCHEMA,
    TABLE_NAME,
    IS_TRANSIENT,
    ROUND(ACTIVE_BYTES / POWER(1024, 3), 4) AS active_gb,
    ROUND(TIME_TRAVEL_BYTES / POWER(1024, 3), 4) AS time_travel_gb,
    ROUND(FAILSAFE_BYTES / POWER(1024, 3), 4) AS failsafe_gb,
    ROUND(RETAINED_FOR_CLONE_BYTES / POWER(1024, 3), 4) AS clone_retained_gb,
    ROUND((ACTIVE_BYTES + TIME_TRAVEL_BYTES + FAILSAFE_BYTES + RETAINED_FOR_CLONE_BYTES) / POWER(1024, 3), 4)
        AS total_gb,
    DELETED
FROM SNOWFLAKE.ACCOUNT_USAGE.TABLE_STORAGE_METRICS
WHERE TABLE_CATALOG LIKE 'SRP\\_<% env %>%'
ORDER BY total_gb DESC
LIMIT 100;

-- Daily database storage trend, including dropped-but-retained data.
SELECT
    USAGE_DATE,
    DATABASE_NAME,
    ROUND(AVERAGE_DATABASE_BYTES / POWER(1024, 3), 4) AS database_gb,
    ROUND(AVERAGE_FAILSAFE_BYTES / POWER(1024, 3), 4) AS failsafe_gb
FROM SNOWFLAKE.ACCOUNT_USAGE.DATABASE_STORAGE_USAGE_HISTORY
WHERE DATABASE_NAME LIKE 'SRP\\_<% env %>%' AND USAGE_DATE >= DATEADD(DAY, -30, CURRENT_DATE())
ORDER BY USAGE_DATE DESC, DATABASE_NAME ASC;
