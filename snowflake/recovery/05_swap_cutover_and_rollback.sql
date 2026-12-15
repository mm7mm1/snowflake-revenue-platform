-- Recovery lab, step 5: blue/green cutover with SWAP WITH, and two rollback paths.
-- Run: snow sql -f snowflake/recovery/05_swap_cutover_and_rollback.sql -D env=DEV
--        -D lab_id=20261214T120000Z
-- Pattern: build the new version next to the live one, validate it, swap names atomically,
-- keep the old version until the release is accepted.
-- Caveats for production use:
--   * SWAP exchanges names, not history. After the swap, AT (TIMESTAMP => pre-deploy) on the
--     live name reads the NEW object's history (which may not reach back that far). Roll back
--     with the old object (now under the _NEXT name), not with Time Travel on the live name.
--   * Streams follow the table object, not the name. Never swap RAW tables that have streams
--     without recreating the stream afterwards (snowflake/operations/stream_recovery.sql).
USE ROLE SYSADMIN;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
USE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:recovery-lab';

-- 1. Pre-deploy checkpoint.
INSERT INTO LAB_META.CHECKPOINTS (CHECKPOINT_NAME, CHECKPOINT_AT, NOTE)
SELECT
    'pre_deploy' AS checkpoint_name,
    CURRENT_TIMESTAMP() AS checkpoint_at,
    'before simulated deployment of CLEAN.PRODUCT_USAGE_EVENTS' AS note;

SET live_rows = (SELECT COUNT(*) FROM CLEAN.PRODUCT_USAGE_EVENTS);
SET live_hash = (SELECT HASH_AGG(*) FROM CLEAN.PRODUCT_USAGE_EVENTS);

-- 2. Build the next version beside the live table (here: a new column).
CREATE TABLE CLEAN.PRODUCT_USAGE_EVENTS_NEXT CLONE CLEAN.PRODUCT_USAGE_EVENTS COPY GRANTS;

ALTER TABLE CLEAN.PRODUCT_USAGE_EVENTS_NEXT ADD COLUMN DEPLOY_MARKER VARCHAR DEFAULT 'v2';

-- 3. Validate before cutover: same rows, and the original columns unchanged.
SELECT
    COUNT(*) = $live_rows AS same_row_count,
    HASH_AGG(
        EVENT_ID, EVENT_NAME, OCCURRED_AT, RECEIVED_AT, CUSTOMER_ID, USER_ID, PAYLOAD, PAYLOAD_HASH,
        _SOURCE_FILE, _INGESTED_AT, _CDC_BATCH_ID, _CDC_PROCESSED_AT
    ) = $live_hash AS same_original_columns
FROM CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

-- 4. Cutover (atomic rename of both tables).
ALTER TABLE CLEAN.PRODUCT_USAGE_EVENTS SWAP WITH CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

SELECT COUNT(*) AS live_has_marker
FROM CLEAN.PRODUCT_USAGE_EVENTS
WHERE DEPLOY_MARKER = 'v2';

-- 5a. Rollback while the old version still exists: swap back.
ALTER TABLE CLEAN.PRODUCT_USAGE_EVENTS SWAP WITH CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

INSERT INTO
    LAB_META.VALIDATION_RESULTS (
        STEP, TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, EXPECTED_HASH, ACTUAL_HASH, PASSED, NOTE, VALIDATED_AT
    )
SELECT
    'rollback_swap_back' AS step,
    'CLEAN.PRODUCT_USAGE_EVENTS' AS table_name,
    $live_rows AS expected_rows,
    COUNT(*) AS actual_rows,
    $live_hash AS expected_hash,
    HASH_AGG(*) AS actual_hash,
    (COUNT(*) = $live_rows AND HASH_AGG(*) = $live_hash) AS passed,
    'second SWAP restores the pre-deploy table' AS note,
    CURRENT_TIMESTAMP() AS validated_at
FROM CLEAN.PRODUCT_USAGE_EVENTS;

-- 5b. Rollback when the old version was already dropped after cutover: cut over again, drop
--     the old version as a careless cleanup would, then UNDROP it and swap back.
ALTER TABLE CLEAN.PRODUCT_USAGE_EVENTS SWAP WITH CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

DROP TABLE CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

UNDROP TABLE CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

ALTER TABLE CLEAN.PRODUCT_USAGE_EVENTS SWAP WITH CLEAN.PRODUCT_USAGE_EVENTS_NEXT;

INSERT INTO
    LAB_META.VALIDATION_RESULTS (
        STEP, TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, EXPECTED_HASH, ACTUAL_HASH, PASSED, NOTE, VALIDATED_AT
    )
SELECT
    'rollback_undrop_swap' AS step,
    'CLEAN.PRODUCT_USAGE_EVENTS' AS table_name,
    $live_rows AS expected_rows,
    COUNT(*) AS actual_rows,
    $live_hash AS expected_hash,
    HASH_AGG(*) AS actual_hash,
    (COUNT(*) = $live_rows AND HASH_AGG(*) = $live_hash) AS passed,
    'UNDROP old version, then SWAP back' AS note,
    CURRENT_TIMESTAMP() AS validated_at
FROM CLEAN.PRODUCT_USAGE_EVENTS;

-- 5c. Whole-database rollback to the pre-deploy point (several objects changed): clone the
--     database AT the checkpoint into a new database and compare it with the lab.
SET pre_deploy_ts = (
    SELECT MAX(CHECKPOINT_AT) FROM LAB_META.CHECKPOINTS
    WHERE CHECKPOINT_NAME = 'pre_deploy'
);

CREATE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>_PIT
CLONE SRP_<% env %>_RECOVERY_LAB_<% lab_id %> AT (TIMESTAMP => $pre_deploy_ts)
IGNORE TABLES WITH INSUFFICIENT DATA RETENTION
COMMENT = 'Point-in-time copy of the recovery lab. Dropped by 99_teardown.sql.';

SELECT
    (SELECT COUNT(*) FROM SRP_<% env %>_RECOVERY_LAB_<% lab_id %>_PIT.CLEAN.PRODUCT_USAGE_EVENTS) AS pit_rows,
    $live_rows AS pre_deploy_rows;

-- In production the point-in-time copy replaces the broken objects. ALTER SCHEMA ... SWAP WITH is
-- documented for two schemas without saying whether they may live in different databases, so
-- do not rely on SRP_DEV.CLEAN SWAP WITH SRP_DEV_PIT.CLEAN; clone the PIT schema into SRP_DEV
-- first (CREATE SCHEMA SRP_DEV.CLEAN_PIT CLONE SRP_DEV_PIT.CLEAN), then swap within SRP_DEV,
-- recreate streams and validate; see docs/recovery.md.
-- https://docs.snowflake.com/en/sql-reference/sql/alter-schema

SELECT *
FROM LAB_META.VALIDATION_RESULTS
WHERE STEP LIKE 'rollback%'
ORDER BY VALIDATED_AT;
