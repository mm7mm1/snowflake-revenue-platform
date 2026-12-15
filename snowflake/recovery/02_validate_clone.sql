-- Recovery lab, step 2: prove that the clone equals the source at the clone point.
-- Run: snow sql -f snowflake/recovery/02_validate_clone.sql -D env=DEV -D lab_id=20261214T120000Z
-- Row counts alone miss changed values; HASH_AGG(*) is order independent and covers every
-- column, so equal (count, hash) pairs mean identical contents (barring hash collisions).
USE ROLE SYSADMIN;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
USE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:recovery-lab';

SET lab_clone_ts = (SELECT MAX(CLONED_AT) FROM LAB_META.LAB_STATE);

CALL LAB_META.SP_COMPARE_WITH_SOURCE(
    'baseline',
    $lab_clone_ts,
    ARRAY_CONSTRUCT(
        'RAW.BILLING_EVENTS',
        'RAW.PRODUCT_USAGE_EVENTS',
        'RAW.CRM_ACCOUNTS',
        'RAW.FX_RATES',
        'CLEAN.BILLING_EVENTS',
        'CLEAN.PRODUCT_USAGE_EVENTS',
        'QUARANTINE.BILLING_EVENTS_REJECTED',
        'QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED',
        'OPS.INGESTION_BATCHES',
        'OPS.FILE_LOAD_AUDIT',
        'OPS.CDC_RUNS'
    )
);

-- Any FALSE here invalidates the rest of the exercise.
SELECT
    COUNT(*) AS tables_checked,
    COUNT_IF(PASSED) AS tables_passed
FROM LAB_META.VALIDATION_RESULTS
WHERE STEP = 'baseline';
