-- Recovery lab, step 3: Time Travel AT / BEFORE after an accidental DELETE, and restore.
-- Run: snow sql -f snowflake/recovery/03_time_travel.sql -D env=DEV -D lab_id=20261214T120000Z
-- Production use of the same pattern: identify the bad statement in QUERY_HISTORY, read the
-- table BEFORE (STATEMENT => id), restore into a clone, validate, then swap (step 5).
-- Standard edition: the statement must be less than 1 day old (retention), and BEFORE
-- (STATEMENT) needs a query id from the last 14 days in any case.
USE ROLE SYSADMIN;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
USE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:recovery-lab';

-- 1. Baseline of the table that will be damaged.
SET rows_before = (SELECT COUNT(*) FROM CLEAN.BILLING_EVENTS);
SET hash_before = (SELECT HASH_AGG(*) FROM CLEAN.BILLING_EVENTS);

-- 2. The "incident": a DELETE with a wrong predicate, inside the lab only.
DELETE FROM CLEAN.BILLING_EVENTS
WHERE EVENT_TYPE LIKE 'invoice.%';

SET bad_statement = LAST_QUERY_ID();

INSERT INTO LAB_META.CHECKPOINTS (CHECKPOINT_NAME, CHECKPOINT_AT, QUERY_ID, NOTE)
SELECT
    'accidental_delete' AS checkpoint_name,
    CURRENT_TIMESTAMP() AS checkpoint_at,
    $bad_statement AS query_id,
    'DELETE of invoice events in lab CLEAN.BILLING_EVENTS' AS note;

-- 3. Read the past: BEFORE the statement and AT an offset (seconds, negative).
SELECT
    $rows_before AS rows_before_incident,
    (SELECT COUNT(*) FROM CLEAN.BILLING_EVENTS) AS rows_now,
    (SELECT COUNT(*) FROM CLEAN.BILLING_EVENTS BEFORE (STATEMENT => $bad_statement)) AS rows_before_statement;

SELECT COUNT(*) AS rows_one_minute_ago
FROM CLEAN.BILLING_EVENTS AT (OFFSET => -60);

-- 4. Restore by clone + swap, which keeps the table's grants and history on the new object
--    only if COPY GRANTS is used; the damaged version is kept for analysis.
CREATE TABLE CLEAN.BILLING_EVENTS_RESTORED
CLONE CLEAN.BILLING_EVENTS BEFORE (STATEMENT => $bad_statement)
COPY GRANTS;

ALTER TABLE CLEAN.BILLING_EVENTS SWAP WITH CLEAN.BILLING_EVENTS_RESTORED;

-- 5. Validate: restored contents equal the pre-incident baseline.
INSERT INTO
    LAB_META.VALIDATION_RESULTS (
        STEP, TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, EXPECTED_HASH, ACTUAL_HASH, PASSED, NOTE, VALIDATED_AT
    )
SELECT
    'time_travel_restore' AS step,
    'CLEAN.BILLING_EVENTS' AS table_name,
    $rows_before AS expected_rows,
    COUNT(*) AS actual_rows,
    $hash_before AS expected_hash,
    HASH_AGG(*) AS actual_hash,
    (COUNT(*) = $rows_before AND HASH_AGG(*) = $hash_before) AS passed,
    'restored with CLONE BEFORE (STATEMENT) + SWAP' AS note,
    CURRENT_TIMESTAMP() AS validated_at
FROM CLEAN.BILLING_EVENTS;

SELECT *
FROM LAB_META.VALIDATION_RESULTS
WHERE STEP = 'time_travel_restore';

-- The damaged copy now carries the name BILLING_EVENTS_RESTORED; it is dropped with the lab.
-- Alternative restore without swapping (keeps the object, e.g. when streams depend on it):
--   INSERT INTO CLEAN.BILLING_EVENTS
--   SELECT * FROM CLEAN.BILLING_EVENTS BEFORE (STATEMENT => $bad_statement) AS b
--   WHERE NOT EXISTS (SELECT 1 FROM CLEAN.BILLING_EVENTS AS c WHERE c.EVENT_ID = b.EVENT_ID);
