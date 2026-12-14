-- Task failure inspection.
-- Run: snow sql -f snowflake/operations/task_failures.sql -D env=DEV
-- INFORMATION_SCHEMA.TASK_HISTORY is real time but covers 7 days and only tasks the role can
-- monitor; SNOWFLAKE.ACCOUNT_USAGE.TASK_HISTORY keeps 365 days with up to 45 minutes latency.
-- Runbook: docs/runbooks/task-suspended.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

-- Current state: "suspended" on a root after failures means SUSPEND_TASK_AFTER_NUM_FAILURES hit.
SHOW TASKS IN SCHEMA OPS;

SELECT
    "name",
    "state",
    "schedule",
    "predecessors",
    "warehouse"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY "name";

-- Failed runs in the last 7 days, newest first. QUERY_ID leads to the failing statement.
SELECT
    NAME,
    STATE,
    ATTEMPT_NUMBER,
    SCHEDULED_TIME,
    QUERY_START_TIME,
    COMPLETED_TIME,
    ERROR_CODE,
    ERROR_MESSAGE,
    QUERY_ID
FROM
    TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
        SCHEDULED_TIME_RANGE_START => DATEADD(DAY, -7, CURRENT_TIMESTAMP()),
        RESULT_LIMIT => 1000,
        ERROR_ONLY => TRUE
    ))
ORDER BY SCHEDULED_TIME DESC;

-- Graph outcomes that need attention, including PARTIAL loads that did not fail any task.
SELECT *
FROM OPS.TASK_GRAPH_RUNS
WHERE NEEDS_ATTENTION
ORDER BY RECORDED_AT DESC
LIMIT 50;

-- Matching audit rows written by the procedures.
SELECT *
FROM OPS.INGESTION_BATCHES
WHERE STATUS IN ('FAILED', 'PARTIAL', 'RUNNING') AND STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
ORDER BY STARTED_AT DESC;

SELECT *
FROM OPS.CDC_RUNS
WHERE STATUS = 'FAILED' AND STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
ORDER BY STARTED_AT DESC;
