-- Positive and negative permission tests for the functional roles (spec 3.5).
-- Run: snow sql -x -f snowflake/tests/permission_tests.sql -D env=TEST
-- The connecting user needs SRP_<ENV>_OWNER, which inherits INGEST, TRANSFORMER, ENGINEER and
-- ANALYST, so it can switch to each role. USE SECONDARY ROLES NONE is essential: users created
-- since 2024 default to secondary roles ALL, which would leak OWNER privileges into every test.
-- Each role block returns (TEST_NAME, ROLE_NAME, EXPECTED, ACTUAL, PASSED) and is followed by
-- an assertion that raises (non-zero exit) when any test of that role failed.
-- Negative tests are harmless if a privilege is wrongly present: DML uses WHERE FALSE, GRANTs
-- repeat privileges that future grants already give, and created objects are dropped below.
-- Procedures: the routine ones are only described, because calling them would load data. The
-- operator ones (retraction, replay) are also called, with arguments they reject before any
-- write, so a privilege that is wrongly present shows up as ERROR, not as a changed row.
-- Snowflake reports a procedure the role may not call as an unknown function; the OWNER block
-- describes the same signatures, so a misspelled name cannot pass as a denial.
-- Probe tables are created first so that a denial on "does not exist or not authorized" means
-- missing privileges, not a missing object.

-- Probes, created by the schema owner; future grants give the reading roles SELECT on them.
USE ROLE SRP_<% env %>_OWNER;
USE SECONDARY ROLES NONE;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:test:permissions';

CREATE OR REPLACE TABLE STAGING.SRP_PERMISSION_PROBE (ID NUMBER) COMMENT = 'Permission test probe.';
CREATE OR REPLACE TABLE INTERMEDIATE.SRP_PERMISSION_PROBE (ID NUMBER) COMMENT = 'Permission test probe.';
CREATE OR REPLACE TABLE CORE.SRP_PERMISSION_PROBE (ID NUMBER) COMMENT = 'Permission test probe.';
CREATE OR REPLACE TABLE MARTS.SRP_PERMISSION_PROBE (ID NUMBER) COMMENT = 'Permission test probe.';
CREATE OR REPLACE TABLE SECURITY.SRP_PERMISSION_PROBE (ID NUMBER) COMMENT = 'Permission test probe.';

-- Analyst: reads CORE and MARTS only, creates nothing.
USE ROLE SRP_<% env %>_ANALYST;
USE SECONDARY ROLES NONE;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;

EXECUTE IMMEDIATE $$
DECLARE
    test_cursor CURSOR FOR
        SELECT
            COLUMN1 AS test_name,
            COLUMN2 AS expected,
            COLUMN3 AS sql_text
        FROM VALUES
            ('analyst_reads_marts', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE'),
            ('analyst_reads_core', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.CORE.SRP_PERMISSION_PROBE'),
            ('analyst_reads_staging', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.STAGING.SRP_PERMISSION_PROBE'),
            ('analyst_reads_intermediate', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.INTERMEDIATE.SRP_PERMISSION_PROBE'),
            ('analyst_reads_raw', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.RAW.BILLING_EVENTS'),
            ('analyst_reads_clean', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.CLEAN.BILLING_EVENTS'),
            ('analyst_reads_quarantine', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.QUARANTINE.BILLING_EVENTS_REJECTED'),
            ('analyst_reads_ops', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.OPS.INGESTION_BATCHES'),
            ('analyst_reads_security', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.SECURITY.SRP_PERMISSION_PROBE'),
            ('analyst_creates_table_in_marts', 'DENIED', 'CREATE TABLE SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE_ANALYST (ID NUMBER)'),
            ('analyst_creates_view_in_marts', 'DENIED', 'CREATE VIEW SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE_ANALYST_V AS SELECT 1 AS ID'),
            ('analyst_creates_schema', 'DENIED', 'CREATE SCHEMA SRP_<% env %>.SRP_PERMISSION_PROBE_ANALYST'),
            ('analyst_writes_marts', 'DENIED', 'DELETE FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE WHERE FALSE'),
            ('analyst_grants_in_managed_schema', 'DENIED', 'GRANT SELECT ON TABLE SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE TO DATABASE ROLE SRP_<% env %>.MARTS_R'),
            ('analyst_describes_load_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)'),
            ('analyst_describes_retraction_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)'),
            ('analyst_describes_replay_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)'),
            ('analyst_calls_retraction', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_RETRACT_EVENT(''srp-permission-probe'', ''billing_events'', ''permission test'')'),
            ('analyst_calls_replay', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(''srp-permission-probe'', TRUE)');
    stmt VARCHAR;
    actual VARCHAR;
    results ARRAY DEFAULT ARRAY_CONSTRUCT();
    results_json VARCHAR;
    rs RESULTSET;
BEGIN
    FOR t IN test_cursor DO
        stmt := t.sql_text;
        BEGIN
            EXECUTE IMMEDIATE :stmt;
            actual := 'ALLOWED';
        EXCEPTION
            WHEN OTHER THEN
                -- Only access-control errors count as DENIED; anything else is reported as an
                -- ERROR so that a broken test never passes as a denial.
                IF (SQLCODE IN (2003, 3001)
                    OR CONTAINS(LOWER(SQLERRM), 'insufficient privileges')
                    OR CONTAINS(LOWER(SQLERRM), 'not authorized')
                    OR CONTAINS(LOWER(SQLERRM), 'unknown user-defined function')) THEN
                    actual := 'DENIED';
                ELSE
                    actual := 'ERROR ' || SQLCODE || ': ' || LEFT(SQLERRM, 300);
                END IF;
        END;
        results := ARRAY_APPEND(
            results, OBJECT_CONSTRUCT('test_name', t.test_name, 'expected', t.expected, 'actual', actual)
        );
    END FOR;
    results_json := TO_JSON(results);
    rs := (
        SELECT
            f.value:test_name::VARCHAR AS test_name,
            CURRENT_ROLE() AS role_name,
            f.value:expected::VARCHAR AS expected,
            f.value:actual::VARCHAR AS actual,
            f.value:expected::VARCHAR = f.value:actual::VARCHAR AS passed
        FROM TABLE(FLATTEN(INPUT => PARSE_JSON(:results_json))) AS f
        ORDER BY f.index
    );
    RETURN TABLE(rs);
END;
$$;

SET failed_tests = (SELECT COUNT_IF(NOT PASSED) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

EXECUTE IMMEDIATE $$
DECLARE
    failed INTEGER;
    permission_test_failed EXCEPTION (-20301, 'Permission tests failed for role ANALYST: see the result above.');
BEGIN
    SELECT $failed_tests INTO :failed;
    IF (failed > 0) THEN
        RAISE permission_test_failed;
    END IF;
    RETURN 'permission tests passed for SRP_<% env %>_ANALYST';
END;
$$;

-- Transformer: reads the ingest layers, writes the dbt layers, cannot write RAW/CLEAN/QUARANTINE.
USE ROLE SRP_<% env %>_TRANSFORMER;
USE SECONDARY ROLES NONE;
USE WAREHOUSE SRP_<% env %>_TRANSFORM_WH;

EXECUTE IMMEDIATE $$
DECLARE
    test_cursor CURSOR FOR
        SELECT
            COLUMN1 AS test_name,
            COLUMN2 AS expected,
            COLUMN3 AS sql_text
        FROM VALUES
            ('transformer_reads_clean', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.CLEAN.BILLING_EVENTS'),
            ('transformer_reads_raw', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.RAW.FX_RATES'),
            ('transformer_reads_quarantine', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.QUARANTINE.BILLING_EVENTS_REJECTED'),
            ('transformer_updates_quarantine', 'DENIED', 'UPDATE SRP_<% env %>.QUARANTINE.BILLING_EVENTS_REJECTED SET RESOLUTION = RESOLUTION WHERE FALSE'),
            ('transformer_inserts_raw', 'DENIED', 'INSERT INTO SRP_<% env %>.RAW.FX_RATES (RATE_DATE) SELECT RATE_DATE FROM SRP_<% env %>.RAW.FX_RATES WHERE FALSE'),
            ('transformer_deletes_clean', 'DENIED', 'DELETE FROM SRP_<% env %>.CLEAN.BILLING_EVENTS WHERE FALSE'),
            ('transformer_creates_table_in_raw', 'DENIED', 'CREATE TABLE SRP_<% env %>.RAW.SRP_PERMISSION_PROBE_TRANSFORMER (ID NUMBER)'),
            ('transformer_reads_security', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.SECURITY.SRP_PERMISSION_PROBE'),
            ('transformer_reads_marts', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE'),
            ('transformer_creates_table_in_core', 'ALLOWED', 'CREATE OR REPLACE TABLE SRP_<% env %>.CORE.SRP_PERMISSION_PROBE_TRANSFORMER (ID NUMBER)'),
            ('transformer_writes_core', 'ALLOWED', 'INSERT INTO SRP_<% env %>.CORE.SRP_PERMISSION_PROBE_TRANSFORMER (ID) VALUES (1)'),
            ('transformer_grants_on_own_table_in_managed_schema', 'DENIED', 'GRANT SELECT ON TABLE SRP_<% env %>.CORE.SRP_PERMISSION_PROBE_TRANSFORMER TO DATABASE ROLE SRP_<% env %>.MARTS_R'),
            ('transformer_drops_own_table', 'ALLOWED', 'DROP TABLE SRP_<% env %>.CORE.SRP_PERMISSION_PROBE_TRANSFORMER'),
            ('transformer_inserts_dbt_run_results', 'ALLOWED', 'INSERT INTO SRP_<% env %>.OPS.DBT_RUN_RESULTS (INVOCATION_ID, RUN_STARTED_AT, NODE_UNIQUE_ID) SELECT INVOCATION_ID, RUN_STARTED_AT, NODE_UNIQUE_ID FROM SRP_<% env %>.OPS.DBT_RUN_RESULTS WHERE FALSE'),
            ('transformer_writes_ingestion_batches', 'DENIED', 'DELETE FROM SRP_<% env %>.OPS.INGESTION_BATCHES WHERE FALSE'),
            ('transformer_describes_load_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)'),
            ('transformer_describes_retraction_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)'),
            ('transformer_describes_replay_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)'),
            ('transformer_calls_retraction', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_RETRACT_EVENT(''srp-permission-probe'', ''billing_events'', ''permission test'')'),
            ('transformer_calls_replay', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(''srp-permission-probe'', TRUE)');
    stmt VARCHAR;
    actual VARCHAR;
    results ARRAY DEFAULT ARRAY_CONSTRUCT();
    results_json VARCHAR;
    rs RESULTSET;
BEGIN
    FOR t IN test_cursor DO
        stmt := t.sql_text;
        BEGIN
            EXECUTE IMMEDIATE :stmt;
            actual := 'ALLOWED';
        EXCEPTION
            WHEN OTHER THEN
                -- Only access-control errors count as DENIED; anything else is reported as an
                -- ERROR so that a broken test never passes as a denial.
                IF (SQLCODE IN (2003, 3001)
                    OR CONTAINS(LOWER(SQLERRM), 'insufficient privileges')
                    OR CONTAINS(LOWER(SQLERRM), 'not authorized')
                    OR CONTAINS(LOWER(SQLERRM), 'unknown user-defined function')) THEN
                    actual := 'DENIED';
                ELSE
                    actual := 'ERROR ' || SQLCODE || ': ' || LEFT(SQLERRM, 300);
                END IF;
        END;
        results := ARRAY_APPEND(
            results, OBJECT_CONSTRUCT('test_name', t.test_name, 'expected', t.expected, 'actual', actual)
        );
    END FOR;
    results_json := TO_JSON(results);
    rs := (
        SELECT
            f.value:test_name::VARCHAR AS test_name,
            CURRENT_ROLE() AS role_name,
            f.value:expected::VARCHAR AS expected,
            f.value:actual::VARCHAR AS actual,
            f.value:expected::VARCHAR = f.value:actual::VARCHAR AS passed
        FROM TABLE(FLATTEN(INPUT => PARSE_JSON(:results_json))) AS f
        ORDER BY f.index
    );
    RETURN TABLE(rs);
END;
$$;

SET failed_tests = (SELECT COUNT_IF(NOT PASSED) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

EXECUTE IMMEDIATE $$
DECLARE
    failed INTEGER;
    permission_test_failed EXCEPTION (-20301, 'Permission tests failed for role TRANSFORMER: see the result above.');
BEGIN
    SELECT $failed_tests INTO :failed;
    IF (failed > 0) THEN
        RAISE permission_test_failed;
    END IF;
    RETURN 'permission tests passed for SRP_<% env %>_TRANSFORMER';
END;
$$;

-- Ingest: writes the ingest layers, cannot read the dbt layers.
USE ROLE SRP_<% env %>_INGEST;
USE SECONDARY ROLES NONE;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

EXECUTE IMMEDIATE $$
DECLARE
    test_cursor CURSOR FOR
        SELECT
            COLUMN1 AS test_name,
            COLUMN2 AS expected,
            COLUMN3 AS sql_text
        FROM VALUES
            ('ingest_reads_raw', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.RAW.BILLING_EVENTS'),
            ('ingest_inserts_raw', 'DENIED', 'INSERT INTO SRP_<% env %>.RAW.FX_RATES (RATE_DATE) SELECT RATE_DATE FROM SRP_<% env %>.RAW.FX_RATES WHERE FALSE'),
            ('ingest_deletes_clean', 'DENIED', 'DELETE FROM SRP_<% env %>.CLEAN.BILLING_EVENTS WHERE FALSE'),
            ('ingest_updates_quarantine', 'DENIED', 'UPDATE SRP_<% env %>.QUARANTINE.BILLING_EVENTS_REJECTED SET RESOLUTION = RESOLUTION WHERE FALSE'),
            ('ingest_deletes_ops_audit', 'DENIED', 'DELETE FROM SRP_<% env %>.OPS.INGESTION_BATCHES WHERE FALSE'),
            ('ingest_reads_landing_stage', 'DENIED', 'SELECT t.$1 FROM @SRP_<% env %>.RAW.LANDING_STAGE (FILE_FORMAT => ''SRP_<% env %>.RAW.FF_JSONL_AS_TEXT'', PATTERN => ''^$'') AS t'),
            ('ingest_describes_load_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)'),
            ('ingest_describes_reference_load_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_LOAD_REFERENCE_DAILY()'),
            ('ingest_describes_billing_cdc_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_CDC_BILLING_EVENTS()'),
            ('ingest_describes_usage_cdc_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_CDC_PRODUCT_USAGE_EVENTS()'),
            ('ingest_describes_finalizer_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RECORD_TASK_GRAPH_RUN(VARCHAR, VARCHAR, VARCHAR, VARCHAR)'),
            ('ingest_reads_stream', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.OPS.STRM_RAW_BILLING_EVENTS WHERE FALSE'),
            ('ingest_reads_marts', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE'),
            ('ingest_reads_core', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.CORE.SRP_PERMISSION_PROBE'),
            ('ingest_reads_staging', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.STAGING.SRP_PERMISSION_PROBE'),
            ('ingest_reads_security', 'DENIED', 'SELECT COUNT(*) FROM SRP_<% env %>.SECURITY.SRP_PERMISSION_PROBE'),
            ('ingest_creates_table_in_marts', 'DENIED', 'CREATE TABLE SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE_INGEST (ID NUMBER)'),
            ('ingest_grants_on_own_task_in_managed_schema', 'DENIED', 'GRANT MONITOR ON TASK SRP_<% env %>.OPS.T_CDC_USAGE TO DATABASE ROLE SRP_<% env %>.RAW_R'),
            ('ingest_describes_retraction_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)'),
            ('ingest_describes_replay_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)'),
            ('ingest_calls_retraction', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_RETRACT_EVENT(''srp-permission-probe'', ''billing_events'', ''permission test'')'),
            ('ingest_calls_replay', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(''srp-permission-probe'', TRUE)');
    stmt VARCHAR;
    actual VARCHAR;
    results ARRAY DEFAULT ARRAY_CONSTRUCT();
    results_json VARCHAR;
    rs RESULTSET;
BEGIN
    FOR t IN test_cursor DO
        stmt := t.sql_text;
        BEGIN
            EXECUTE IMMEDIATE :stmt;
            actual := 'ALLOWED';
        EXCEPTION
            WHEN OTHER THEN
                -- Only access-control errors count as DENIED; anything else is reported as an
                -- ERROR so that a broken test never passes as a denial.
                IF (SQLCODE IN (2003, 3001)
                    OR CONTAINS(LOWER(SQLERRM), 'insufficient privileges')
                    OR CONTAINS(LOWER(SQLERRM), 'not authorized')
                    OR CONTAINS(LOWER(SQLERRM), 'unknown user-defined function')) THEN
                    actual := 'DENIED';
                ELSE
                    actual := 'ERROR ' || SQLCODE || ': ' || LEFT(SQLERRM, 300);
                END IF;
        END;
        results := ARRAY_APPEND(
            results, OBJECT_CONSTRUCT('test_name', t.test_name, 'expected', t.expected, 'actual', actual)
        );
    END FOR;
    results_json := TO_JSON(results);
    rs := (
        SELECT
            f.value:test_name::VARCHAR AS test_name,
            CURRENT_ROLE() AS role_name,
            f.value:expected::VARCHAR AS expected,
            f.value:actual::VARCHAR AS actual,
            f.value:expected::VARCHAR = f.value:actual::VARCHAR AS passed
        FROM TABLE(FLATTEN(INPUT => PARSE_JSON(:results_json))) AS f
        ORDER BY f.index
    );
    RETURN TABLE(rs);
END;
$$;

SET failed_tests = (SELECT COUNT_IF(NOT PASSED) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

EXECUTE IMMEDIATE $$
DECLARE
    failed INTEGER;
    permission_test_failed EXCEPTION (-20301, 'Permission tests failed for role INGEST: see the result above.');
BEGIN
    SELECT $failed_tests INTO :failed;
    IF (failed > 0) THEN
        RAISE permission_test_failed;
    END IF;
    RETURN 'permission tests passed for SRP_<% env %>_INGEST';
END;
$$;

-- Engineer: reads every layer. In DEV it inherits INGEST and may call the routine procedures,
-- in TEST it may not, so those are not asserted here; operator procedures are denied in both.
USE ROLE SRP_<% env %>_ENGINEER;
USE SECONDARY ROLES NONE;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;

EXECUTE IMMEDIATE $$
DECLARE
    test_cursor CURSOR FOR
        SELECT
            COLUMN1 AS test_name,
            COLUMN2 AS expected,
            COLUMN3 AS sql_text
        FROM VALUES
            ('engineer_reads_raw', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.RAW.BILLING_EVENTS'),
            ('engineer_reads_marts', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE'),
            ('engineer_deletes_clean', 'DENIED', 'DELETE FROM SRP_<% env %>.CLEAN.BILLING_EVENTS WHERE FALSE'),
            ('engineer_inserts_corrections', 'DENIED', 'INSERT INTO SRP_<% env %>.OPS.QUARANTINE_CORRECTIONS (QUARANTINE_ID) SELECT QUARANTINE_ID FROM SRP_<% env %>.OPS.QUARANTINE_CORRECTIONS WHERE FALSE'),
            ('engineer_writes_marts', 'DENIED', 'DELETE FROM SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE WHERE FALSE'),
            ('engineer_describes_retraction_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)'),
            ('engineer_describes_replay_procedure', 'DENIED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)'),
            ('engineer_calls_retraction', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_RETRACT_EVENT(''srp-permission-probe'', ''billing_events'', ''permission test'')'),
            ('engineer_calls_replay', 'DENIED', 'CALL SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(''srp-permission-probe'', TRUE)');
    stmt VARCHAR;
    actual VARCHAR;
    results ARRAY DEFAULT ARRAY_CONSTRUCT();
    results_json VARCHAR;
    rs RESULTSET;
BEGIN
    FOR t IN test_cursor DO
        stmt := t.sql_text;
        BEGIN
            EXECUTE IMMEDIATE :stmt;
            actual := 'ALLOWED';
        EXCEPTION
            WHEN OTHER THEN
                -- Only access-control errors count as DENIED; anything else is reported as an
                -- ERROR so that a broken test never passes as a denial.
                IF (SQLCODE IN (2003, 3001)
                    OR CONTAINS(LOWER(SQLERRM), 'insufficient privileges')
                    OR CONTAINS(LOWER(SQLERRM), 'not authorized')
                    OR CONTAINS(LOWER(SQLERRM), 'unknown user-defined function')) THEN
                    actual := 'DENIED';
                ELSE
                    actual := 'ERROR ' || SQLCODE || ': ' || LEFT(SQLERRM, 300);
                END IF;
        END;
        results := ARRAY_APPEND(
            results, OBJECT_CONSTRUCT('test_name', t.test_name, 'expected', t.expected, 'actual', actual)
        );
    END FOR;
    results_json := TO_JSON(results);
    rs := (
        SELECT
            f.value:test_name::VARCHAR AS test_name,
            CURRENT_ROLE() AS role_name,
            f.value:expected::VARCHAR AS expected,
            f.value:actual::VARCHAR AS actual,
            f.value:expected::VARCHAR = f.value:actual::VARCHAR AS passed
        FROM TABLE(FLATTEN(INPUT => PARSE_JSON(:results_json))) AS f
        ORDER BY f.index
    );
    RETURN TABLE(rs);
END;
$$;

SET failed_tests = (SELECT COUNT_IF(NOT PASSED) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

EXECUTE IMMEDIATE $$
DECLARE
    failed INTEGER;
    permission_test_failed EXCEPTION (-20301, 'Permission tests failed for role ENGINEER: see the result above.');
BEGIN
    SELECT $failed_tests INTO :failed;
    IF (failed > 0) THEN
        RAISE permission_test_failed;
    END IF;
    RETURN 'permission tests passed for SRP_<% env %>_ENGINEER';
END;
$$;

-- Owner: the only role that can grant in managed access schemas.
USE ROLE SRP_<% env %>_OWNER;
USE SECONDARY ROLES NONE;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

EXECUTE IMMEDIATE $$
DECLARE
    test_cursor CURSOR FOR
        SELECT
            COLUMN1 AS test_name,
            COLUMN2 AS expected,
            COLUMN3 AS sql_text
        FROM VALUES
            ('owner_grants_in_managed_schema', 'ALLOWED', 'GRANT SELECT ON TABLE SRP_<% env %>.MARTS.SRP_PERMISSION_PROBE TO DATABASE ROLE SRP_<% env %>.MARTS_R'),
            ('owner_reads_raw', 'ALLOWED', 'SELECT COUNT(*) FROM SRP_<% env %>.RAW.BILLING_EVENTS'),
            ('owner_describes_retraction_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)'),
            ('owner_describes_replay_procedure', 'ALLOWED', 'DESCRIBE PROCEDURE SRP_<% env %>.OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)');
    stmt VARCHAR;
    actual VARCHAR;
    results ARRAY DEFAULT ARRAY_CONSTRUCT();
    results_json VARCHAR;
    rs RESULTSET;
BEGIN
    FOR t IN test_cursor DO
        stmt := t.sql_text;
        BEGIN
            EXECUTE IMMEDIATE :stmt;
            actual := 'ALLOWED';
        EXCEPTION
            WHEN OTHER THEN
                -- Only access-control errors count as DENIED; anything else is reported as an
                -- ERROR so that a broken test never passes as a denial.
                IF (SQLCODE IN (2003, 3001)
                    OR CONTAINS(LOWER(SQLERRM), 'insufficient privileges')
                    OR CONTAINS(LOWER(SQLERRM), 'not authorized')
                    OR CONTAINS(LOWER(SQLERRM), 'unknown user-defined function')) THEN
                    actual := 'DENIED';
                ELSE
                    actual := 'ERROR ' || SQLCODE || ': ' || LEFT(SQLERRM, 300);
                END IF;
        END;
        results := ARRAY_APPEND(
            results, OBJECT_CONSTRUCT('test_name', t.test_name, 'expected', t.expected, 'actual', actual)
        );
    END FOR;
    results_json := TO_JSON(results);
    rs := (
        SELECT
            f.value:test_name::VARCHAR AS test_name,
            CURRENT_ROLE() AS role_name,
            f.value:expected::VARCHAR AS expected,
            f.value:actual::VARCHAR AS actual,
            f.value:expected::VARCHAR = f.value:actual::VARCHAR AS passed
        FROM TABLE(FLATTEN(INPUT => PARSE_JSON(:results_json))) AS f
        ORDER BY f.index
    );
    RETURN TABLE(rs);
END;
$$;

SET failed_tests = (SELECT COUNT_IF(NOT PASSED) FROM TABLE(RESULT_SCAN(LAST_QUERY_ID())));

EXECUTE IMMEDIATE $$
DECLARE
    failed INTEGER;
    permission_test_failed EXCEPTION (-20301, 'Permission tests failed for role OWNER: see the result above.');
BEGIN
    SELECT $failed_tests INTO :failed;
    IF (failed > 0) THEN
        RAISE permission_test_failed;
    END IF;
    RETURN 'permission tests passed for SRP_<% env %>_OWNER';
END;
$$;


-- Cleanup, including objects that a failed negative test may have created.
USE ROLE SRP_<% env %>_OWNER;
USE SECONDARY ROLES NONE;

DROP TABLE IF EXISTS STAGING.SRP_PERMISSION_PROBE;
DROP TABLE IF EXISTS INTERMEDIATE.SRP_PERMISSION_PROBE;
DROP TABLE IF EXISTS CORE.SRP_PERMISSION_PROBE;
DROP TABLE IF EXISTS CORE.SRP_PERMISSION_PROBE_TRANSFORMER;
DROP TABLE IF EXISTS MARTS.SRP_PERMISSION_PROBE;
DROP TABLE IF EXISTS MARTS.SRP_PERMISSION_PROBE_ANALYST;
DROP VIEW IF EXISTS MARTS.SRP_PERMISSION_PROBE_ANALYST_V;
DROP TABLE IF EXISTS MARTS.SRP_PERMISSION_PROBE_INGEST;
DROP TABLE IF EXISTS RAW.SRP_PERMISSION_PROBE_TRANSFORMER;
DROP TABLE IF EXISTS SECURITY.SRP_PERMISSION_PROBE;
DROP SCHEMA IF EXISTS SRP_PERMISSION_PROBE_ANALYST;
