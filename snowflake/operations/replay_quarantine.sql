-- Replay quarantined lines (spec 3.2) through RAW and the stream.
-- Typical case: the cause was fixed in the CDC contract checks, so the original line is now
-- valid and is submitted unchanged. For an edited line, insert the correction yourself (step 2b).
-- Run: snow sql -f snowflake/operations/replay_quarantine.sql -D env=DEV -D source=billing
--        -D error_code=CONTRACT_VIOLATION -D from_date=2025-01-01 -D to_date=2025-01-08
--        -D dry_run=TRUE
-- dry_run=TRUE only shows candidates and the procedure's preview. Re-run with dry_run=FALSE
-- after review. Range is on QUARANTINED_AT, [from_date, to_date) in UTC.
-- Procedure: OPS.SP_REPLAY_QUARANTINE (V012). Runbook: docs/runbooks/quarantine-spike.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:ops:replay';

-- 1. What would be replayed, grouped by cause.
WITH unresolved AS (
    SELECT
        'billing' AS source,
        ERROR_CODE,
        ERROR_DETAIL,
        QUARANTINED_AT
    FROM QUARANTINE.BILLING_EVENTS_REJECTED
    WHERE RESOLVED_AT IS NULL
    UNION ALL
    SELECT
        'usage' AS source,
        ERROR_CODE,
        ERROR_DETAIL,
        QUARANTINED_AT
    FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
    WHERE RESOLVED_AT IS NULL
)

SELECT
    ERROR_CODE,
    LEFT(ERROR_DETAIL, 160) AS error_detail,
    COUNT(*) AS lines,
    MIN(QUARANTINED_AT) AS first_seen,
    MAX(QUARANTINED_AT) AS last_seen
FROM unresolved
WHERE
    source = '<% source %>'
    AND ERROR_CODE = '<% error_code %>'
    AND QUARANTINED_AT >= '<% from_date %>'::TIMESTAMP_TZ
    AND QUARANTINED_AT < '<% to_date %>'::TIMESTAMP_TZ
GROUP BY ERROR_CODE, LEFT(ERROR_DETAIL, 160)
ORDER BY lines DESC;

-- 2a. Submit the unchanged lines as corrections (skipped when dry_run=TRUE). Records that
-- already have an unapplied correction are left alone.
INSERT INTO OPS.QUARANTINE_CORRECTIONS (SOURCE, QUARANTINE_ID, CORRECTED_LINE)
SELECT
    q.source_name,
    q.QUARANTINE_ID,
    q.RAW_LINE
FROM (
    SELECT
        'billing_events' AS source_name,
        QUARANTINE_ID,
        RAW_LINE,
        ERROR_CODE,
        QUARANTINED_AT
    FROM QUARANTINE.BILLING_EVENTS_REJECTED
    WHERE '<% source %>' = 'billing' AND RESOLVED_AT IS NULL
    UNION ALL
    SELECT
        'product_usage_events' AS source_name,
        QUARANTINE_ID,
        RAW_LINE,
        ERROR_CODE,
        QUARANTINED_AT
    FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
    WHERE '<% source %>' = 'usage' AND RESOLVED_AT IS NULL
) AS q
WHERE
    NOT <% dry_run %>
    AND q.ERROR_CODE = '<% error_code %>'
    AND q.QUARANTINED_AT >= '<% from_date %>'::TIMESTAMP_TZ
    AND q.QUARANTINED_AT < '<% to_date %>'::TIMESTAMP_TZ
    AND NOT EXISTS (
        SELECT 1
        FROM OPS.QUARANTINE_CORRECTIONS AS c
        WHERE c.QUARANTINE_ID = q.QUARANTINE_ID AND c.APPLIED_AT IS NULL
    );

-- 2b. Edited line instead (run by hand, one row per record):
-- INSERT INTO OPS.QUARANTINE_CORRECTIONS (SOURCE, QUARANTINE_ID, CORRECTED_LINE)
-- VALUES ('billing_events', '<QUARANTINE_ID>', '<full corrected NDJSON line>');

-- 2c. Replay every unapplied correction of the source (dry_run=TRUE only previews).
CALL OPS.SP_REPLAY_QUARANTINE('<% source %>', <% dry_run %>);

-- 3. Push the replayed rows through CDC now (no-op when the stream is empty).
EXECUTE IMMEDIATE $$
BEGIN
    IF ('<% source %>' = 'billing') THEN
        CALL OPS.SP_CDC_BILLING_EVENTS();
    ELSEIF ('<% source %>' = 'usage') THEN
        CALL OPS.SP_CDC_PRODUCT_USAGE_EVENTS();
    END IF;
    RETURN 'cdc step done';
END;
$$;

-- 4. Outcome: replayed lines that failed again are new unresolved records of a replay- batch.
SELECT
    ERROR_CODE,
    COUNT(*) AS lines
FROM QUARANTINE.BILLING_EVENTS_REJECTED
WHERE '<% source %>' = 'billing' AND STARTSWITH(_LOAD_BATCH_ID, 'replay-') AND RESOLVED_AT IS NULL
GROUP BY ERROR_CODE
UNION ALL
SELECT
    ERROR_CODE,
    COUNT(*) AS lines
FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
WHERE '<% source %>' = 'usage' AND STARTSWITH(_LOAD_BATCH_ID, 'replay-') AND RESOLVED_AT IS NULL
GROUP BY ERROR_CODE;
