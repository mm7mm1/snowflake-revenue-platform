-- Snowpipe status for RAW.PIPE_PRODUCT_USAGE (exists only when the optional migrations ran).
-- Run: snow sql -f snowflake/operations/pipe_status.sql -D env=DEV
-- Runbook: docs/runbooks/failed-load.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

-- executionState RUNNING | PAUSED | STOPPED_*; pendingFileCount; last ingest and last Pub/Sub
-- message timestamps; error / fault when the notification channel is broken.
WITH s AS (
    SELECT PARSE_JSON(SYSTEM$PIPE_STATUS('RAW.PIPE_PRODUCT_USAGE')) AS status
)

SELECT
    status:executionState::VARCHAR AS execution_state,
    status:pendingFileCount::NUMBER AS pending_files,
    status:lastIngestedTimestamp::VARCHAR AS last_ingested_at,
    status:lastIngestedFilePath::VARCHAR AS last_ingested_file,
    status:lastReceivedMessageTimestamp::VARCHAR AS last_message_at,
    status:error::VARCHAR AS error,
    status:fault::VARCHAR AS fault,
    status
FROM s;

-- Per-file load history (pipe and bulk, last 24 hours; the table function keeps 14 days).
SELECT
    FILE_NAME,
    STATUS,
    ROW_PARSED,
    ROW_COUNT,
    FIRST_ERROR_MESSAGE,
    PIPE_NAME,
    PIPE_RECEIVED_TIME,
    LAST_LOAD_TIME
FROM
    TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
        TABLE_NAME => 'RAW.PRODUCT_USAGE_EVENTS',
        START_TIME => DATEADD(HOUR, -24, CURRENT_TIMESTAMP())
    ))
ORDER BY LAST_LOAD_TIME DESC
LIMIT 200;

-- Pipe files that were not loaded completely (last 14 days). The pipe keeps ON_ERROR =
-- SKIP_FILE, whose behaviour on a table with a stream is documented as possibly unexpected
-- (see V102), so a partial load (ROW_COUNT < ROW_PARSED) or a skipped file is surfaced here.
-- Expected result: no rows. A skipped file is re-delivered under a new name or loaded with
-- CALL OPS.SP_LOAD_SOURCE('usage', <from>, <to>, FALSE) after the pipe is paused.
SELECT
    FILE_NAME,
    STATUS,
    ROW_PARSED,
    ROW_COUNT,
    ERROR_COUNT,
    FIRST_ERROR_MESSAGE,
    LAST_LOAD_TIME
FROM
    TABLE(INFORMATION_SCHEMA.COPY_HISTORY(
        TABLE_NAME => 'RAW.PRODUCT_USAGE_EVENTS',
        START_TIME => DATEADD(DAY, -14, CURRENT_TIMESTAMP())
    ))
WHERE
    PIPE_NAME IS NOT NULL
    AND (UPPER(STATUS) <> 'LOADED' OR ROW_COUNT <> ROW_PARSED)
ORDER BY LAST_LOAD_TIME DESC;

-- Recovery actions (run deliberately, not as part of this check):
--   files staged in the last 7 days that were missed (e.g. notifications lost):
--     ALTER PIPE RAW.PIPE_PRODUCT_USAGE REFRESH PREFIX = 'date=2026-12-14/';
--   a pipe paused for more than 14 days is stale and needs:
--     SELECT SYSTEM$PIPE_FORCE_RESUME('RAW.PIPE_PRODUCT_USAGE');
--   anything older than 7 days: CALL OPS.SP_LOAD_SOURCE('usage', <from>, <to>, FALSE);
--     bulk COPY does not see the pipe's load metadata, so pick a range that contains only
--     files the pipe never loaded (check COPY_HISTORY above); otherwise RAW gets duplicates
--     (CLEAN stays correct through the CDC dedup) and the audit counts diverge.
