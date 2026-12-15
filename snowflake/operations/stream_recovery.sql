-- Recovery of a stale (or otherwise unusable) CDC stream by full idempotent reprocessing.
-- Run: snow sql -f snowflake/operations/stream_recovery.sql -D env=DEV -D source=billing
--
-- Why this is valid for an append-only stream: SHOW_INITIAL_ROWS = TRUE makes the first
-- consumption return every row present in RAW at creation time as an INSERT, followed by
-- normal inserts after that. RAW is append-only and never loses rows, so this delta is a
-- superset of everything the stale stream would have returned. The CDC procedure is
-- idempotent over re-reads: MERGE inserts only EVENT_IDs missing from CLEAN, and quarantine
-- inserts skip (batch, file, row, error code) keys already recorded. The result therefore
-- equals processing every RAW row once. Cost: one full scan of the RAW table.
--
-- Not valid:
--   * recreating without SHOW_INITIAL_ROWS: rows loaded between the last consumption and the
--     recreation would never be processed;
--   * AT (TIMESTAMP => last consumption): a stale offset is outside retention by definition.
-- For a stream that is NOT stale but must be recreated (definition change), keep its offset:
--   CREATE OR REPLACE STREAM OPS.STRM_RAW_BILLING_EVENTS ON TABLE RAW.BILLING_EVENTS
--       AT (STREAM => 'OPS.STRM_RAW_BILLING_EVENTS') APPEND_ONLY = TRUE;
-- After RAW itself was replaced (restore, swap), the stream must be recreated as below: it is
-- bound to the old table.
-- Runbook: docs/runbooks/stale-stream.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:ops:stream-recovery';

-- 1. Stop the consumers so nothing reads the stream while it is replaced.
ALTER TASK OPS.T_INGEST_BILLING_ROOT SUSPEND;
ALTER TASK OPS.T_CDC_USAGE SUSPEND;

-- 2. Evidence before the change.
SHOW STREAMS IN SCHEMA OPS;

SELECT
    "name",
    "stale",
    "stale_after"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- 3. Recreate with initial rows. CREATE OR REPLACE drops grants, so SELECT is re-granted.
EXECUTE IMMEDIATE $$
BEGIN
    IF ('<% source %>' = 'billing') THEN
        CREATE OR REPLACE STREAM OPS.STRM_RAW_BILLING_EVENTS
            ON TABLE RAW.BILLING_EVENTS
            APPEND_ONLY = TRUE
            SHOW_INITIAL_ROWS = TRUE
            COMMENT = 'CDC input for OPS.SP_CDC_BILLING_EVENTS. Recreated by stream_recovery.sql.';
        GRANT SELECT ON STREAM OPS.STRM_RAW_BILLING_EVENTS TO DATABASE ROLE SRP_<% env %>.RAW_RW;
    ELSEIF ('<% source %>' = 'usage') THEN
        CREATE OR REPLACE STREAM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS
            ON TABLE RAW.PRODUCT_USAGE_EVENTS
            APPEND_ONLY = TRUE
            SHOW_INITIAL_ROWS = TRUE
            COMMENT = 'CDC input for OPS.SP_CDC_PRODUCT_USAGE_EVENTS. Recreated by stream_recovery.sql.';
        GRANT SELECT ON STREAM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS TO DATABASE ROLE SRP_<% env %>.RAW_RW;
    ELSE
        RETURN 'source must be billing or usage; nothing changed';
    END IF;
    RETURN 'stream recreated for <% source %>';
END;
$$;

-- 4. Reprocess everything once (one transaction; rolls back as a whole on error).
EXECUTE IMMEDIATE $$
BEGIN
    IF ('<% source %>' = 'billing') THEN
        CALL OPS.SP_CDC_BILLING_EVENTS();
    ELSEIF ('<% source %>' = 'usage') THEN
        CALL OPS.SP_CDC_PRODUCT_USAGE_EVENTS();
    END IF;
    RETURN 'reprocessed <% source %>';
END;
$$;

-- 5. Verify: ROWS_READ equals the RAW row count; ROWS_INSERTED is the number of events that
--    were missing because of the stale stream (often 0).
SELECT
    r.*,
    (SELECT COUNT(*) FROM RAW.BILLING_EVENTS) AS raw_rows_billing,
    (SELECT COUNT(*) FROM RAW.PRODUCT_USAGE_EVENTS) AS raw_rows_usage
FROM OPS.CDC_RUNS AS r
WHERE r.SOURCE = '<% source %>'
ORDER BY r.STARTED_AT DESC
LIMIT 1;

-- 6. Resume with snowflake/operations/resume_tasks.sql.
