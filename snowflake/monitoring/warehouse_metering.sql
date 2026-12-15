-- Warehouse credits per day and month to date against the resource monitor quota.
-- Run: snow sql -f snowflake/monitoring/warehouse_metering.sql -D env=DEV -D credit_price_usd=3.00
-- credit_price_usd is the contract price per credit (edition, region and contract dependent).
-- ACCOUNT_USAGE views lag by up to 3 hours (QUERY_ATTRIBUTION_HISTORY up to 8 hours) and need a
-- role with the SNOWFLAKE database role USAGE_VIEWER, which an administrator grants once:
--   GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE SRP_<ENV>_ENGINEER;
-- The views are account-wide; every query filters on the SRP_<ENV>_ prefix.
USE ROLE SRP_<% env %>_ENGINEER;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:cost';

SELECT
    DATE_TRUNC(DAY, START_TIME)::DATE AS usage_date,
    WAREHOUSE_NAME,
    ROUND(SUM(CREDITS_USED_COMPUTE), 4) AS compute_credits,
    ROUND(SUM(CREDITS_USED_CLOUD_SERVICES), 4) AS cloud_services_credits,
    ROUND(SUM(CREDITS_USED), 4) AS credits,
    ROUND(SUM(CREDITS_USED) * <% credit_price_usd %>, 2) AS est_cost_usd
FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
WHERE
    WAREHOUSE_NAME LIKE 'SRP\\_<% env %>\\_%'
    AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
GROUP BY DATE_TRUNC(DAY, START_TIME)::DATE, WAREHOUSE_NAME
ORDER BY usage_date DESC, WAREHOUSE_NAME ASC;

-- Month to date versus the quota (dev 20, test 10 credits). Cloud services are billed only above
-- 10 % of daily compute, so CREDITS_USED overstates the bill slightly; the monitor counts both.
SELECT
    ROUND(SUM(CREDITS_USED), 3) AS credits_month_to_date,
    IFF('<% env %>' = 'TEST', 10, 20) AS monthly_quota,
    ROUND(100 * SUM(CREDITS_USED) / IFF('<% env %>' = 'TEST', 10, 20), 1) AS pct_of_quota,
    ROUND(
        SUM(CREDITS_USED) / GREATEST(DATEDIFF(HOUR, DATE_TRUNC(MONTH, CURRENT_TIMESTAMP()), CURRENT_TIMESTAMP()), 1)
        * 24 * DAY(LAST_DAY(CURRENT_DATE())),
        2
    ) AS projected_month_credits,
    ROUND(SUM(CREDITS_USED) * <% credit_price_usd %>, 2) AS est_cost_usd_month_to_date
FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
WHERE
    WAREHOUSE_NAME LIKE 'SRP\\_<% env %>\\_%'
    AND START_TIME >= DATE_TRUNC(MONTH, CURRENT_TIMESTAMP());
