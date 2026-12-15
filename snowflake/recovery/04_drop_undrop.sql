-- Recovery lab, step 4: DROP / UNDROP of a table and a schema, and recovery of a table that was
-- replaced by CREATE OR REPLACE (the old version is a dropped table with the same name).
-- Run: snow sql -f snowflake/recovery/04_drop_undrop.sql -D env=DEV -D lab_id=20261214T120000Z
-- UNDROP works only within the retention period (Standard edition: 1 day). After that the data
-- is in Fail-safe, which only Snowflake Support can recover from; it is not self-service.
USE ROLE SYSADMIN;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
USE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:recovery-lab';

-- Table.
SET usage_rows = (SELECT COUNT(*) FROM CLEAN.PRODUCT_USAGE_EVENTS);

DROP TABLE CLEAN.PRODUCT_USAGE_EVENTS;

SHOW TABLES HISTORY LIKE 'PRODUCT_USAGE_EVENTS' IN SCHEMA CLEAN;

UNDROP TABLE CLEAN.PRODUCT_USAGE_EVENTS;

SELECT
    $usage_rows AS rows_before_drop,
    COUNT(*) AS rows_after_undrop,
    COUNT(*) = $usage_rows AS passed
FROM CLEAN.PRODUCT_USAGE_EVENTS;

-- Schema (all child objects come back with it).
DROP SCHEMA MARTS;

UNDROP SCHEMA MARTS;

SHOW TABLES IN SCHEMA MARTS;

-- CREATE OR REPLACE: the replaced version is retained as a dropped table. Because a live table
-- now has the name, the live one is renamed first, then the old one is undropped.
CREATE TABLE LAB_META.REPLACE_DEMO CLONE CLEAN.BILLING_EVENTS;

SET demo_rows = (SELECT COUNT(*) FROM LAB_META.REPLACE_DEMO);

CREATE OR REPLACE TABLE LAB_META.REPLACE_DEMO (WRONG_COLUMN NUMBER);

ALTER TABLE LAB_META.REPLACE_DEMO RENAME TO LAB_META.REPLACE_DEMO_BAD;

UNDROP TABLE LAB_META.REPLACE_DEMO;

INSERT INTO
    LAB_META.VALIDATION_RESULTS (
        STEP, TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, PASSED, NOTE, VALIDATED_AT
    )
SELECT
    'undrop_after_replace' AS step,
    'LAB_META.REPLACE_DEMO' AS table_name,
    $demo_rows AS expected_rows,
    COUNT(*) AS actual_rows,
    COUNT(*) = $demo_rows AS passed,
    'rename live table, UNDROP replaced version' AS note,
    CURRENT_TIMESTAMP() AS validated_at
FROM LAB_META.REPLACE_DEMO;

SELECT *
FROM LAB_META.VALIDATION_RESULTS
WHERE STEP = 'undrop_after_replace';
