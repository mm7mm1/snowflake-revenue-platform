-- Failed or incomplete work in the last 7 days. Runbooks: docs/runbooks/failed-load.md,
-- corrupt-file.md, task-suspended.md.
-- Run: snow sql -f snowflake/monitoring/failed_batches.sql -D env=DEV
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:monitoring:failures';

-- Batches. RUNNING for more than an hour means the procedure died without its error handler
-- (for example a statement timeout of the task); such rows stay RUNNING.
SELECT
    BATCH_ID,
    SOURCE,
    STATUS,
    STARTED_AT,
    FINISHED_AT,
    FILES_SEEN,
    FILES_LOADED,
    FILES_FAILED,
    ERROR_CLASS,
    LEFT(ERROR_MESSAGE, 300) AS error_message
FROM OPS.INGESTION_BATCHES
WHERE
    STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
    AND (
        STATUS IN ('FAILED', 'PARTIAL')
        OR (STATUS = 'RUNNING' AND STARTED_AT < DATEADD(HOUR, -1, CURRENT_TIMESTAMP()))
    )
ORDER BY STARTED_AT DESC;

-- Files not loaded (data error isolated by the per-file COPY fallback, unsafe name, unreadable
-- or invalid CRM header), with the first error. Scheduled loads skip such a file until it is
-- re-delivered (newer LAST_MODIFIED) or loaded with a date range.
SELECT
    a.SOURCE,
    a.FILE_NAME,
    a.ROWS_PARSED,
    a.FIRST_ERROR,
    a.LOGGED_AT,
    a.BATCH_ID
FROM OPS.FILE_LOAD_AUDIT AS a
WHERE
    a.STATUS = 'LOAD_FAILED'
    AND a.LOGGED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
    -- A later successful load of the same file closes the failure.
    AND NOT EXISTS (
        SELECT 1
        FROM OPS.FILE_LOAD_AUDIT AS later
        WHERE later.FILE_NAME = a.FILE_NAME AND later.STATUS = 'LOADED' AND later.LOGGED_AT > a.LOGGED_AT
    )
ORDER BY a.LOGGED_AT DESC;

SELECT
    CDC_BATCH_ID,
    SOURCE,
    STARTED_AT,
    LEFT(ERROR_MESSAGE, 300) AS error_message
FROM OPS.CDC_RUNS
WHERE STATUS = 'FAILED' AND STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
ORDER BY STARTED_AT DESC;

SELECT
    ROOT_TASK_NAME,
    GRAPH_SCHEDULED_AT,
    STATUS,
    LOAD_STATUS,
    CDC_STATUS,
    LEFT(FIRST_ERROR, 300) AS first_error
FROM OPS.TASK_GRAPH_RUNS
WHERE NEEDS_ATTENTION AND RECORDED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())
ORDER BY RECORDED_AT DESC;

-- dbt nodes that did not succeed (written by the dbt on-run-end hook).
SELECT
    INVOCATION_ID,
    RUN_STARTED_AT,
    COMMAND,
    NODE_NAME,
    RESOURCE_TYPE,
    STATUS,
    FAILURES,
    LEFT(MESSAGE, 300) AS message
FROM OPS.DBT_RUN_RESULTS
WHERE
    STATUS NOT IN ('success', 'pass', 'skipped')
    AND RUN_STARTED_AT >= DATEADD(DAY, -7, CURRENT_TIMESTAMP())::TIMESTAMP_NTZ
ORDER BY RUN_STARTED_AT DESC;
