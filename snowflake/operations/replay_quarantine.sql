-- Replay quarantined lines after the cause was fixed in the CDC contract checks.
-- Run: snow sql -f snowflake/operations/replay_quarantine.sql -D env=DEV -D source=billing
--        -D error_code=CONTRACT_VIOLATION -D from_date=2025-01-01 -D to_date=2025-01-08
--        -D dry_run=TRUE
-- Re-run with dry_run=FALSE after reviewing the candidates. Range is on QUARANTINED_AT,
-- [from_date, to_date) in UTC. See OPS.SP_REPLAY_QUARANTINE (V012) for idempotency.
-- Runbook: docs/runbooks/quarantine-spike.md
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

-- 2. Replay (dry_run=TRUE only counts).
CALL OPS.SP_REPLAY_QUARANTINE(
    '<% source %>',
    '<% error_code %>',
    '<% from_date %>'::TIMESTAMP_TZ,
    '<% to_date %>'::TIMESTAMP_TZ,
    <% dry_run %>
);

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

-- 4. Outcome: replayed lines that failed again are new unresolved rows with a REPLAY- batch.
SELECT
    ERROR_CODE,
    COUNT(*) AS lines
FROM QUARANTINE.BILLING_EVENTS_REJECTED
WHERE '<% source %>' = 'billing' AND STARTSWITH(_LOAD_BATCH_ID, 'REPLAY-') AND RESOLVED_AT IS NULL
GROUP BY ERROR_CODE
UNION ALL
SELECT
    ERROR_CODE,
    COUNT(*) AS lines
FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
WHERE '<% source %>' = 'usage' AND STARTSWITH(_LOAD_BATCH_ID, 'REPLAY-') AND RESOLVED_AT IS NULL
GROUP BY ERROR_CODE;
