-- Suspend all scheduled processing, e.g. before maintenance, at the end of a DEV test
-- window, or when the resource monitor is close to its quota.
-- Run: snow sql -f snowflake/operations/suspend_tasks.sql -D env=DEV
-- Roots first so no new graph run starts; a run already executing finishes.
USE ROLE SRP_<% env %>_INGEST;
USE DATABASE SRP_<% env %>;

ALTER TASK IF EXISTS OPS.T_INGEST_BILLING_ROOT SUSPEND;
ALTER TASK IF EXISTS OPS.T_INGEST_REFERENCE_DAILY SUSPEND;
ALTER TASK IF EXISTS OPS.T_CDC_USAGE SUSPEND;
ALTER TASK IF EXISTS OPS.T_CDC_BILLING SUSPEND;
ALTER TASK IF EXISTS OPS.T_FINALIZE_BILLING SUSPEND;

SHOW TASKS IN SCHEMA OPS;

SELECT
    "name",
    "state"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY "name";
