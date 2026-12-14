-- Resume the task graphs after a validated deployment (tasks are created suspended).
-- Run: snow sql -f snowflake/operations/resume_tasks.sql -D env=DEV
-- Children and the finalizer are resumed before the root: a running root with suspended
-- children would load files without processing them.
-- Cost: an hourly graph keeps SRP_<ENV>_INGEST_WH billed for at least 1 minute per run; see
-- docs/cost-management.md before leaving DEV running around the clock.
USE ROLE SRP_<% env %>_INGEST;
USE DATABASE SRP_<% env %>;

ALTER TASK OPS.T_FINALIZE_BILLING RESUME;
ALTER TASK OPS.T_CDC_BILLING RESUME;
ALTER TASK OPS.T_INGEST_BILLING_ROOT RESUME;
ALTER TASK OPS.T_CDC_USAGE RESUME;
ALTER TASK OPS.T_INGEST_REFERENCE_DAILY RESUME;

SHOW TASKS IN SCHEMA OPS;

SELECT
    "name",
    "state",
    "schedule",
    "predecessors",
    "warehouse"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY "name";
