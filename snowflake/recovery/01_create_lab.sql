-- Recovery lab, step 1: zero-copy clone of the environment database.
-- Run: snow sql -f snowflake/recovery/01_create_lab.sql -D env=DEV -D lab_id=20261214T120000Z
-- Every later step touches ONLY SRP_<ENV>_RECOVERY_LAB_<lab_id>; the source database is only
-- read. Use a fresh lab_id (UTC timestamp) per exercise: CREATE fails if the lab exists, on
-- purpose, so a re-run never mixes two exercises.
--
-- SYSADMIN is used because the clone needs CREATE DATABASE, which the environment roles do not
-- have, and OWNERSHIP of the cloned tasks, streams and pipes, which SYSADMIN inherits through
-- SRP_<ENV>_OWNER. Run against DEV; the lab costs storage only for partitions changed in it.
-- Standard edition: Time Travel is at most 1 day (DATA_RETENTION_TIME_IN_DAYS = 1 by default
-- in this project), so the AT point must be less than 24 hours old.
USE ROLE SYSADMIN;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET TIMEZONE = 'UTC';
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:recovery-lab';

-- A point slightly in the past so that the AT clause never refers to the future.
SET lab_clone_ts = (SELECT DATEADD(SECOND, -5, CURRENT_TIMESTAMP())::TIMESTAMP_LTZ);

-- Tables whose history was purged are skipped instead of failing the whole clone; the
-- validation step reports them as missing.
CREATE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>
CLONE SRP_<% env %> AT (TIMESTAMP => $lab_clone_ts)
IGNORE TABLES WITH INSUFFICIENT DATA RETENTION
COMMENT = 'Disposable recovery lab. Drop with snowflake/recovery/99_teardown.sql.';

USE DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;

CREATE SCHEMA LAB_META COMMENT = 'Lab bookkeeping; exists only in recovery lab databases.';

CREATE TABLE LAB_META.LAB_STATE (
    LAB_ID VARCHAR NOT NULL,
    SOURCE_DATABASE VARCHAR NOT NULL,
    CLONED_AT TIMESTAMP_LTZ NOT NULL,
    CREATED_BY VARCHAR NOT NULL,
    CREATED_AT TIMESTAMP_LTZ NOT NULL
);

CREATE TABLE LAB_META.CHECKPOINTS (
    CHECKPOINT_NAME VARCHAR NOT NULL,
    CHECKPOINT_AT TIMESTAMP_LTZ NOT NULL,
    QUERY_ID VARCHAR,
    NOTE VARCHAR
);

CREATE TABLE LAB_META.VALIDATION_RESULTS (
    STEP VARCHAR NOT NULL,
    TABLE_NAME VARCHAR NOT NULL,
    EXPECTED_ROWS NUMBER(38, 0),
    ACTUAL_ROWS NUMBER(38, 0),
    EXPECTED_HASH NUMBER(38, 0),
    ACTUAL_HASH NUMBER(38, 0),
    PASSED BOOLEAN,
    NOTE VARCHAR,
    VALIDATED_AT TIMESTAMP_LTZ NOT NULL
);

INSERT INTO LAB_META.LAB_STATE (LAB_ID, SOURCE_DATABASE, CLONED_AT, CREATED_BY, CREATED_AT)
SELECT
    '<% lab_id %>' AS lab_id,
    'SRP_<% env %>' AS source_database,
    $lab_clone_ts AS cloned_at,
    CURRENT_USER() AS created_by,
    CURRENT_TIMESTAMP() AS created_at;

-- Cloned tasks and pipes must never run: the lab shares the landing bucket with the source
-- environment. Cloned auto-ingest pipes start as STOPPED_CLONED; pausing makes it explicit.
ALTER TASK IF EXISTS OPS.T_INGEST_BILLING_ROOT SUSPEND;
ALTER TASK IF EXISTS OPS.T_CDC_USAGE SUSPEND;
ALTER TASK IF EXISTS OPS.T_INGEST_REFERENCE_DAILY SUSPEND;
ALTER PIPE IF EXISTS RAW.PIPE_PRODUCT_USAGE SET PIPE_EXECUTION_PAUSED = TRUE;

-- Compares row count and HASH_AGG(*) of each table in the lab with the source database AS OF a
-- point in time. Caller's rights so that it reads the source with the operator's role.
CREATE PROCEDURE LAB_META.SP_COMPARE_WITH_SOURCE(STEP VARCHAR, AS_OF TIMESTAMP_LTZ, TABLE_LIST ARRAY)
RETURNS TABLE (
    TABLE_NAME VARCHAR,
    EXPECTED_ROWS NUMBER,
    ACTUAL_ROWS NUMBER,
    EXPECTED_HASH NUMBER,
    ACTUAL_HASH NUMBER,
    PASSED BOOLEAN,
    NOTE VARCHAR
)
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    source_db VARCHAR;
    as_of_text VARCHAR;
    tbl VARCHAR;
    sql_text VARCHAR;
    exp_rows NUMBER;
    act_rows NUMBER;
    exp_hash NUMBER;
    act_hash NUMBER;
    rs RESULTSET;
BEGIN
    SELECT SOURCE_DATABASE INTO :source_db FROM LAB_META.LAB_STATE LIMIT 1;
    as_of_text := TO_VARCHAR(AS_OF, 'YYYY-MM-DD HH24:MI:SS.FF9 TZH:TZM');
    FOR i IN 0 TO ARRAY_SIZE(TABLE_LIST) - 1 DO
        tbl := TABLE_LIST[i]::VARCHAR;
        BEGIN
            sql_text := 'SELECT COUNT(*), HASH_AGG(*) FROM ' || source_db || '.' || tbl
                || ' AT (TIMESTAMP => ''' || as_of_text || '''::TIMESTAMP_LTZ)';
            EXECUTE IMMEDIATE :sql_text;
            SELECT $1, $2 INTO :exp_rows, :exp_hash FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
            sql_text := 'SELECT COUNT(*), HASH_AGG(*) FROM ' || CURRENT_DATABASE() || '.' || tbl;
            EXECUTE IMMEDIATE :sql_text;
            SELECT $1, $2 INTO :act_rows, :act_hash FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
            INSERT INTO LAB_META.VALIDATION_RESULTS
                (STEP, TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, EXPECTED_HASH, ACTUAL_HASH, PASSED, NOTE, VALIDATED_AT)
            SELECT
                :STEP, :tbl, :exp_rows, :act_rows, :exp_hash, :act_hash,
                (:exp_rows = :act_rows AND EQUAL_NULL(:exp_hash, :act_hash)), NULL, CURRENT_TIMESTAMP();
        EXCEPTION
            WHEN OTHER THEN
                INSERT INTO LAB_META.VALIDATION_RESULTS (STEP, TABLE_NAME, PASSED, NOTE, VALIDATED_AT)
                SELECT :STEP, :tbl, FALSE, LEFT(:SQLERRM, 500), CURRENT_TIMESTAMP();
        END;
    END FOR;
    rs := (
        SELECT TABLE_NAME, EXPECTED_ROWS, ACTUAL_ROWS, EXPECTED_HASH, ACTUAL_HASH, PASSED, NOTE
        FROM LAB_META.VALIDATION_RESULTS
        WHERE STEP = :STEP
        ORDER BY TABLE_NAME
    );
    RETURN TABLE(rs);
END;
$$;

SHOW TASKS IN DATABASE SRP_<% env %>_RECOVERY_LAB_<% lab_id %>;

SELECT
    "name",
    "state"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

SELECT * FROM LAB_META.LAB_STATE;
