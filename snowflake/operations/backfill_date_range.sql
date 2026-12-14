-- Historical backfill of one source for a range of DELIVERY dates (date= partitions).
-- Run: snow sql -f snowflake/operations/backfill_date_range.sql -D env=DEV -D source=billing
--        -D from_date=2025-01-01 -D to_date=2025-01-31 -D force=FALSE
--
-- Load metadata semantics (COPY keeps per-table load metadata for 64 days):
--   force=FALSE  files loaded within the last 64 days are skipped; files older than 64 days
--                whose status is unknown are loaded (LOAD_UNCERTAIN_FILES = TRUE), which can
--                re-load a file that was in fact loaded long ago.
--   force=TRUE   every file in the range is loaded again (FORCE = TRUE).
-- Either way RAW may receive duplicate rows; that is safe because CDC keeps the first copy
-- per EVENT_ID and never updates CLEAN. Only genuinely missing events reach CLEAN.
-- Limits: at most 92 days per call; the bucket deletes objects after 90 days, so older
-- deliveries must be restored to the landing path first. With Snowpipe enabled, bulk and pipe
-- metadata are independent: a usage backfill re-loads files the pipe already loaded.
USE ROLE SRP_<% env %>_INGEST;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:ops:backfill';

CALL OPS.SP_LOAD_SOURCE('<% source %>', '<% from_date %>'::DATE, '<% to_date %>'::DATE, <% force %>);

SET backfill_batch_id = (SELECT $1:batch_id::VARCHAR FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

SELECT *
FROM OPS.INGESTION_BATCHES
WHERE BATCH_ID = $backfill_batch_id;

SELECT
    STATUS,
    COUNT(*) AS files,
    SUM(ROWS_LOADED) AS rows_loaded
FROM OPS.FILE_LOAD_AUDIT
WHERE BATCH_ID = $backfill_batch_id
GROUP BY STATUS;

-- Event sources: process the new RAW rows now instead of waiting for the next task run.
-- The CDC lock serialises this call with a concurrently running task.
EXECUTE IMMEDIATE $$
BEGIN
    IF ('<% source %>' = 'billing') THEN
        CALL OPS.SP_CDC_BILLING_EVENTS();
    ELSEIF ('<% source %>' = 'usage') THEN
        CALL OPS.SP_CDC_PRODUCT_USAGE_EVENTS();
    END IF;
    RETURN 'cdc step done for <% source %>';
END;
$$;

-- Expect ROWS_DUPLICATE to absorb re-loaded events and ROWS_INSERTED to count only missing ones.
SELECT *
FROM OPS.CDC_RUNS
WHERE SOURCE = '<% source %>'
ORDER BY STARTED_AT DESC
LIMIT 3;
