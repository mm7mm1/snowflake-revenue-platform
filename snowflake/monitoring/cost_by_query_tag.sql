-- Compute cost by query tag (tasks: srp:<env>:task:<name>, dbt: srp:<env>:dbt..., operations:
-- srp:<env>:ops:...). Tags are compared in lower case because dbt and tasks differ in case.
-- Run: snow sql -f snowflake/monitoring/cost_by_query_tag.sql -D env=DEV -D credit_price_usd=3.00
-- Limitations of QUERY_ATTRIBUTION_HISTORY: warehouse idle time (including the 60 s
-- auto-suspend tail and the 60 s minimum per resume) is not attributed, queries of about
-- 100 ms or less are excluded, and cloud services, serverless features, storage and transfer
-- are not included. The attributed sum is therefore lower than WAREHOUSE_METERING_HISTORY; the
-- second query shows the unattributed remainder.
-- ACCOUNT_USAGE views lag by up to 3 hours (QUERY_ATTRIBUTION_HISTORY up to 8 hours) and need a
-- role with the SNOWFLAKE database role USAGE_VIEWER, which an administrator grants once:
--   GRANT DATABASE ROLE SNOWFLAKE.USAGE_VIEWER TO ROLE SRP_<ENV>_ENGINEER;
-- The views are account-wide; every query filters on the SRP_<ENV>_ prefix.
USE ROLE SRP_<% env %>_ENGINEER;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:cost';

SELECT
    COALESCE(NULLIF(LOWER(QUERY_TAG), ''), '(untagged)') AS query_tag,
    WAREHOUSE_NAME,
    COUNT(*) AS queries,
    ROUND(SUM(CREDITS_ATTRIBUTED_COMPUTE), 4) AS attributed_credits,
    ROUND(SUM(CREDITS_ATTRIBUTED_COMPUTE) * <% credit_price_usd %>, 2) AS est_cost_usd
FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_ATTRIBUTION_HISTORY
WHERE
    WAREHOUSE_NAME LIKE 'SRP\\_<% env %>\\_%'
    AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
GROUP BY COALESCE(NULLIF(LOWER(QUERY_TAG), ''), '(untagged)'), WAREHOUSE_NAME
ORDER BY attributed_credits DESC;

WITH attributed AS (
    SELECT
        WAREHOUSE_NAME,
        SUM(CREDITS_ATTRIBUTED_COMPUTE) AS attributed_credits
    FROM SNOWFLAKE.ACCOUNT_USAGE.QUERY_ATTRIBUTION_HISTORY
    WHERE
        WAREHOUSE_NAME LIKE 'SRP\\_<% env %>\\_%'
        AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
    GROUP BY WAREHOUSE_NAME
),

metered AS (
    SELECT
        WAREHOUSE_NAME,
        SUM(CREDITS_USED_COMPUTE) AS compute_credits
    FROM SNOWFLAKE.ACCOUNT_USAGE.WAREHOUSE_METERING_HISTORY
    WHERE
        WAREHOUSE_NAME LIKE 'SRP\\_<% env %>\\_%'
        AND START_TIME >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
    GROUP BY WAREHOUSE_NAME
)

SELECT
    m.WAREHOUSE_NAME,
    ROUND(m.compute_credits, 4) AS metered_compute_credits,
    ROUND(COALESCE(a.attributed_credits, 0), 4) AS attributed_credits,
    ROUND(m.compute_credits - COALESCE(a.attributed_credits, 0), 4) AS unattributed_idle_credits,
    ROUND(100 * (1 - COALESCE(a.attributed_credits, 0) / NULLIF(m.compute_credits, 0)), 1) AS pct_idle
FROM metered AS m
LEFT JOIN attributed AS a ON m.WAREHOUSE_NAME = a.WAREHOUSE_NAME
ORDER BY m.WAREHOUSE_NAME;
