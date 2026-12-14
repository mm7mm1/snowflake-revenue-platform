-- Close quarantine rows that will not be replayed: PAYLOAD_CONFLICT after the decision to keep
-- the first delivered version (KEPT_ORIGINAL), or genuinely bad records (DISCARDED).
-- Run: snow sql -f snowflake/operations/resolve_quarantine.sql -D env=DEV -D source=billing
--        -D error_code=PAYLOAD_CONFLICT -D resolution=KEPT_ORIGINAL
--        -D from_date=2025-01-01 -D to_date=2025-01-08 -D dry_run=TRUE
-- dry_run=TRUE previews and updates nothing. The update is reversible (set RESOLVED_AT and
-- RESOLUTION back to NULL); RAW and CLEAN are never touched.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';

-- Preview, including the CLEAN version that was kept for conflicts.
SELECT
    q.EVENT_ID,
    q.ERROR_CODE,
    q.ERROR_DETAIL,
    q._SOURCE_FILE,
    q._SOURCE_FILE_ROW_NUMBER,
    c._SOURCE_FILE AS kept_source_file,
    c._CDC_PROCESSED_AT AS kept_at
FROM QUARANTINE.BILLING_EVENTS_REJECTED AS q
LEFT JOIN CLEAN.BILLING_EVENTS AS c
    ON q.EVENT_ID = c.EVENT_ID
WHERE
    '<% source %>' = 'billing'
    AND q.RESOLVED_AT IS NULL
    AND q.ERROR_CODE = '<% error_code %>'
    AND q.QUARANTINED_AT >= '<% from_date %>'::TIMESTAMP_TZ
    AND q.QUARANTINED_AT < '<% to_date %>'::TIMESTAMP_TZ
ORDER BY q.QUARANTINED_AT
LIMIT 200;

UPDATE QUARANTINE.BILLING_EVENTS_REJECTED
SET
    RESOLVED_AT = CURRENT_TIMESTAMP(),
    RESOLUTION = '<% resolution %>:' || CURRENT_USER() || ':' || TO_VARCHAR(CURRENT_DATE())
WHERE
    '<% source %>' = 'billing'
    AND NOT <% dry_run %>
    AND '<% resolution %>' IN ('KEPT_ORIGINAL', 'DISCARDED')
    AND RESOLVED_AT IS NULL
    AND ERROR_CODE = '<% error_code %>'
    AND QUARANTINED_AT >= '<% from_date %>'::TIMESTAMP_TZ
    AND QUARANTINED_AT < '<% to_date %>'::TIMESTAMP_TZ;

UPDATE QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED
SET
    RESOLVED_AT = CURRENT_TIMESTAMP(),
    RESOLUTION = '<% resolution %>:' || CURRENT_USER() || ':' || TO_VARCHAR(CURRENT_DATE())
WHERE
    '<% source %>' = 'usage'
    AND NOT <% dry_run %>
    AND '<% resolution %>' IN ('KEPT_ORIGINAL', 'DISCARDED')
    AND RESOLVED_AT IS NULL
    AND ERROR_CODE = '<% error_code %>'
    AND QUARANTINED_AT >= '<% from_date %>'::TIMESTAMP_TZ
    AND QUARANTINED_AT < '<% to_date %>'::TIMESTAMP_TZ;
