-- Atomic publication of the daily facts (spec 4.1, dbt/macros/range_replace.sql).
-- Runs the scripting block that the dbt strategy sends, on probe tables, and checks that
--   1. a failed insert raises, leaves no open transaction and keeps every row, also after the
--      next DDL of the session (DDL commits whatever transaction is still open)
--   2. a successful run replaces the range and removes a day that became empty.
-- Run: snow sql -x -f snowflake/tests/atomic_publication_test.sql -D env=TEST
-- NOT EXECUTED against an account yet: Snowflake does not document whether an anonymous block
-- may contain BEGIN TRANSACTION, so this file is the first thing to run before the first dbt
-- build. tests/e2e/test_atomic_publication.py keeps the block below equal to the macro output.
-- What one session cannot show (a concurrent reader) is in docs/cloud-execution-plan.md.
USE ROLE SRP_<% env %>_TRANSFORMER;
USE SECONDARY ROLES NONE;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_TRANSFORM_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:test:atomic_publication';

CREATE OR REPLACE TABLE CORE.SRP_ATOMIC_PROBE (DATE_DAY DATE NOT NULL, AMOUNT NUMBER NOT NULL)
COMMENT = 'Atomic publication test probe.';
INSERT INTO CORE.SRP_ATOMIC_PROBE (DATE_DAY, AMOUNT)
VALUES ('2025-01-01', 1), ('2025-01-02', 2), ('2025-01-03', 3);
CREATE OR REPLACE TEMPORARY TABLE CORE.SRP_ATOMIC_PROBE_NEW (DATE_DAY DATE, AMOUNT NUMBER);
CREATE OR REPLACE TEMPORARY TABLE CORE.SRP_ATOMIC_PROBE_RESULTS (
    CHECK_NAME VARCHAR,
    EXPECTED VARCHAR,
    ACTUAL VARCHAR
);

EXECUTE IMMEDIATE $$
DECLARE
    replace_range VARCHAR DEFAULT '
begin
    begin transaction;
    delete from SRP_<% env %>.CORE.SRP_ATOMIC_PROBE where date_day >= cast(''2025-01-02'' as date);
    insert into SRP_<% env %>.CORE.SRP_ATOMIC_PROBE ("DATE_DAY", "AMOUNT")
    select "DATE_DAY", "AMOUNT" from SRP_<% env %>.CORE.SRP_ATOMIC_PROBE_NEW;
    commit;
    return ''replaced date_day >= 2025-01-02'';
exception
    when other then
        rollback;
        raise;
end;
';
    outcome VARCHAR;
    open_transaction VARCHAR;
    stored VARCHAR;
BEGIN
    -- 1. The second row violates NOT NULL, so the insert fails after the delete.
    INSERT INTO CORE.SRP_ATOMIC_PROBE_NEW (DATE_DAY, AMOUNT) VALUES ('2025-01-02', 20), ('2025-01-03', NULL);
    BEGIN
        EXECUTE IMMEDIATE :replace_range;
        outcome := 'succeeded';
    EXCEPTION
        WHEN OTHER THEN
            outcome := 'failed: ' || LEFT(SQLERRM, 300);
    END;
    SELECT COALESCE(CURRENT_TRANSACTION()::VARCHAR, 'none') INTO :open_transaction;
    CREATE OR REPLACE TEMPORARY TABLE CORE.SRP_ATOMIC_PROBE_NEW (DATE_DAY DATE, AMOUNT NUMBER);
    SELECT LISTAGG(TO_CHAR(DATE_DAY, 'DD') || '=' || AMOUNT, ',') WITHIN GROUP (ORDER BY DATE_DAY)
    INTO :stored
    FROM CORE.SRP_ATOMIC_PROBE;
    INSERT INTO CORE.SRP_ATOMIC_PROBE_RESULTS
    SELECT 'failed_insert_raises', 'NULL result in a non-nullable column',
        IFF(CONTAINS(LOWER(:outcome), 'null'), 'NULL result in a non-nullable column', :outcome)
    UNION ALL
    SELECT 'failed_insert_leaves_no_transaction', 'none', :open_transaction
    UNION ALL
    SELECT 'failed_insert_keeps_every_day', '01=1,02=2,03=3', :stored;

    -- 2. Day 03 has no new row: it became empty and must disappear.
    INSERT INTO CORE.SRP_ATOMIC_PROBE_NEW (DATE_DAY, AMOUNT) VALUES ('2025-01-02', 20);
    EXECUTE IMMEDIATE :replace_range;
    SELECT COALESCE(CURRENT_TRANSACTION()::VARCHAR, 'none') INTO :open_transaction;
    SELECT LISTAGG(TO_CHAR(DATE_DAY, 'DD') || '=' || AMOUNT, ',') WITHIN GROUP (ORDER BY DATE_DAY)
    INTO :stored
    FROM CORE.SRP_ATOMIC_PROBE;
    INSERT INTO CORE.SRP_ATOMIC_PROBE_RESULTS
    SELECT 'success_leaves_no_transaction', 'none', :open_transaction
    UNION ALL
    SELECT 'success_replaces_range_and_drops_empty_day', '01=1,02=20', :stored;
    RETURN 'atomic publication checks recorded';
END;
$$;

SELECT
    CHECK_NAME,
    EXPECTED,
    ACTUAL,
    EXPECTED = ACTUAL AS passed
FROM CORE.SRP_ATOMIC_PROBE_RESULTS
ORDER BY CHECK_NAME;

DROP TABLE IF EXISTS CORE.SRP_ATOMIC_PROBE;

EXECUTE IMMEDIATE $$
DECLARE
    passed_checks INTEGER;
    atomic_publication_failed EXCEPTION (-20302, 'Atomic publication test failed: see the result above.');
BEGIN
    SELECT COUNT_IF(EXPECTED = ACTUAL) INTO :passed_checks FROM CORE.SRP_ATOMIC_PROBE_RESULTS;
    IF (passed_checks <> 5) THEN
        RAISE atomic_publication_failed;
    END IF;
    RETURN 'atomic publication test passed';
END;
$$;
