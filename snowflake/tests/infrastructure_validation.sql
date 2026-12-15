-- Infrastructure validation for one environment, run after every deployment.
-- Run: snow sql -x -f snowflake/tests/infrastructure_validation.sql -D env=TEST
-- Output: one row per check (CHECK_NAME, OBJECT_NAME, EXPECTED, ACTUAL, PASSED); the last
-- statement raises when any PASSED is FALSE, so the command exits non-zero.
-- Runs as SRP_<ENV>_OWNER, as in CI. The resource monitor is owned by ACCOUNTADMIN (only it can
-- create monitors); Terraform grants MONITOR on it to SRP_<ENV>_OWNER, so a monitor that this
-- role cannot see, or a warehouse without it, FAILS the run: spend control is not optional.
-- The service user check stays SKIPPED (PASSED NULL) because SRP_<ENV>_OWNER cannot list user
-- grants; run that section as SECURITYADMIN for coverage.
-- Expected values come from spec 3, 3.4 and 3.5.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:test:infrastructure';

CREATE OR REPLACE TEMPORARY TABLE OPS.TMP_INFRA_CHECKS (
    CHECK_NAME VARCHAR,
    OBJECT_NAME VARCHAR,
    EXPECTED VARCHAR,
    ACTUAL VARCHAR,
    PASSED BOOLEAN
);

-- 1. Warehouses: size, auto-suspend, auto-resume, single cluster, resource monitor.
SHOW WAREHOUSES LIKE 'SRP\\_<% env %>\\_%';

CREATE OR REPLACE TEMPORARY TABLE OPS.TMP_INFRA_WAREHOUSES AS
SELECT
    "name" AS warehouse_name,
    OBJECT_CONSTRUCT(*) AS w
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

INSERT INTO OPS.TMP_INFRA_CHECKS
WITH expected AS (
    SELECT
        'SRP_<% env %>_' || COLUMN1 || '_WH' AS warehouse_name,
        COLUMN2 AS timeout_s
    FROM VALUES ('INGEST', 1800), ('TRANSFORM', 1800), ('ANALYTICS', 600)
),

checks AS (
    SELECT
        e.warehouse_name,
        'warehouse_exists' AS check_name,
        'present' AS expected_value,
        IFF(w.warehouse_name IS NULL, 'missing', 'present') AS actual_value
    FROM expected AS e
    LEFT JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
    UNION ALL
    SELECT
        e.warehouse_name,
        'warehouse_size' AS check_name,
        'XSMALL' AS expected_value,
        UPPER(REPLACE(w.w:"size"::VARCHAR, '-', '')) AS actual_value
    FROM expected AS e
    INNER JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
    UNION ALL
    SELECT
        e.warehouse_name,
        'warehouse_auto_suspend_s' AS check_name,
        '60' AS expected_value,
        w.w:"auto_suspend"::VARCHAR AS actual_value
    FROM expected AS e
    INNER JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
    UNION ALL
    SELECT
        e.warehouse_name,
        'warehouse_auto_resume' AS check_name,
        'true' AS expected_value,
        LOWER(w.w:"auto_resume"::VARCHAR) AS actual_value
    FROM expected AS e
    INNER JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
    UNION ALL
    SELECT
        e.warehouse_name,
        'warehouse_max_cluster_count' AS check_name,
        '1' AS expected_value,
        COALESCE(w.w:"max_cluster_count"::VARCHAR, '1') AS actual_value
    FROM expected AS e
    INNER JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
    UNION ALL
    SELECT
        e.warehouse_name,
        'warehouse_resource_monitor' AS check_name,
        'SRP_<% env %>_RM' AS expected_value,
        UPPER(w.w:"resource_monitor"::VARCHAR) AS actual_value
    FROM expected AS e
    INNER JOIN OPS.TMP_INFRA_WAREHOUSES AS w ON e.warehouse_name = w.warehouse_name
)

SELECT
    check_name,
    warehouse_name,
    expected_value,
    actual_value,
    EQUAL_NULL(expected_value, actual_value) AS passed
FROM checks;

-- 2. Statement timeouts are warehouse parameters, not SHOW WAREHOUSES columns.
EXECUTE IMMEDIATE $$
DECLARE
    wh_cursor CURSOR FOR
        SELECT
            'SRP_<% env %>_' || COLUMN1 || '_WH' AS warehouse_name,
            COLUMN2::VARCHAR AS timeout_s
        FROM VALUES ('INGEST', 1800), ('TRANSFORM', 1800), ('ANALYTICS', 600);
    wh_name VARCHAR;
    expected_timeout VARCHAR;
    actual_timeout VARCHAR;
BEGIN
    FOR wh IN wh_cursor DO
        wh_name := wh.warehouse_name;
        expected_timeout := wh.timeout_s;
        BEGIN
            EXECUTE IMMEDIATE 'SHOW PARAMETERS LIKE ''STATEMENT_TIMEOUT_IN_SECONDS'' IN WAREHOUSE ' || wh_name;
            SELECT "value" INTO :actual_timeout FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
            INSERT INTO OPS.TMP_INFRA_CHECKS
            SELECT 'warehouse_statement_timeout_s', :wh_name, :expected_timeout, :actual_timeout,
                :expected_timeout = :actual_timeout;
        EXCEPTION
            WHEN OTHER THEN
                INSERT INTO OPS.TMP_INFRA_CHECKS
                SELECT 'warehouse_statement_timeout_s', :wh_name, :expected_timeout, LEFT(:SQLERRM, 300), FALSE;
        END;
    END FOR;
    RETURN 'timeouts checked';
END;
$$;

-- 3. Resource monitor quota and triggers. Visible to SRP_<ENV>_OWNER through the MONITOR grant
--    (terraform/modules/snowflake_environment/warehouses.tf); not visible means FAIL.
--    https://docs.snowflake.com/en/user-guide/resource-monitors
EXECUTE IMMEDIATE $$
DECLARE
    monitors INTEGER;
    show_query_id VARCHAR;
    expected_quota VARCHAR DEFAULT IFF('<% env %>' = 'TEST', '10', '20');
BEGIN
    SHOW RESOURCE MONITORS LIKE 'SRP\\_<% env %>\\_RM';
    show_query_id := LAST_QUERY_ID();
    SELECT COUNT(*) INTO :monitors FROM TABLE(RESULT_SCAN(:show_query_id));
    IF (monitors = 0) THEN
        INSERT INTO OPS.TMP_INFRA_CHECKS
        SELECT 'resource_monitor_quota', 'SRP_<% env %>_RM', :expected_quota,
            'not visible to ' || CURRENT_ROLE() || ' (missing monitor or missing MONITOR grant)', FALSE;
    ELSE
        INSERT INTO OPS.TMP_INFRA_CHECKS
        WITH m AS (
            SELECT OBJECT_CONSTRUCT(*) AS r FROM TABLE(RESULT_SCAN(:show_query_id))
        )
        SELECT 'resource_monitor_quota', 'SRP_<% env %>_RM', :expected_quota,
            TO_VARCHAR(r:"credit_quota"::NUMBER), r:"credit_quota"::NUMBER = :expected_quota::NUMBER
        FROM m
        UNION ALL
        SELECT 'resource_monitor_frequency', 'SRP_<% env %>_RM', 'MONTHLY',
            UPPER(r:"frequency"::VARCHAR), UPPER(r:"frequency"::VARCHAR) = 'MONTHLY'
        FROM m
        UNION ALL
        SELECT 'resource_monitor_triggers', 'SRP_<% env %>_RM', 'notify 75,90; suspend 100; immediate 110',
            'notify ' || REPLACE(r:"notify_at"::VARCHAR, '%', '') || '; suspend '
            || REPLACE(r:"suspend_at"::VARCHAR, '%', '') || '; immediate '
            || REPLACE(r:"suspend_immediately_at"::VARCHAR, '%', ''),
            REPLACE(REPLACE(r:"notify_at"::VARCHAR, '%', ''), ' ', '') = '75,90'
            AND REPLACE(r:"suspend_at"::VARCHAR, '%', '') = '100'
            AND REPLACE(r:"suspend_immediately_at"::VARCHAR, '%', '') = '110'
        FROM m;
    END IF;
    RETURN 'resource monitor checked';
EXCEPTION
    WHEN OTHER THEN
        INSERT INTO OPS.TMP_INFRA_CHECKS
        SELECT 'resource_monitor_quota', 'SRP_<% env %>_RM', :expected_quota, 'error: ' || LEFT(:SQLERRM, 300), FALSE;
        RETURN 'resource monitor check failed';
END;
$$;

-- 4. Schemas: every expected schema exists, owned by OWNER, with managed access; no other
--    schema without managed access (PUBLIC is dropped by Terraform).
SHOW SCHEMAS IN DATABASE SRP_<% env %>;

CREATE OR REPLACE TEMPORARY TABLE OPS.TMP_INFRA_SCHEMAS AS
SELECT
    "name" AS schema_name,
    "owner" AS owner_role,
    COALESCE("options", '') AS schema_options
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "name" <> 'INFORMATION_SCHEMA';

INSERT INTO OPS.TMP_INFRA_CHECKS
WITH expected AS (
    SELECT COLUMN1 AS schema_name
    FROM VALUES
        ('RAW'), ('CLEAN'), ('QUARANTINE'), ('OPS'), ('STAGING'), ('INTERMEDIATE'), ('CORE'),
        ('MARTS'), ('MONITORING'), ('SECURITY')
),

all_names AS (
    SELECT schema_name FROM expected
    UNION DISTINCT
    SELECT schema_name FROM OPS.TMP_INFRA_SCHEMAS
)

SELECT
    'schema_managed_access' AS check_name,
    a.schema_name AS object_name,
    'present, MANAGED ACCESS, owner SRP_<% env %>_OWNER' AS expected_value,
    CASE
        WHEN s.schema_name IS NULL THEN 'missing'
        ELSE
            IFF(CONTAINS(UPPER(s.schema_options), 'MANAGED ACCESS'), 'MANAGED ACCESS', 'not managed')
            || ', owner ' || s.owner_role
    END AS actual_value,
    s.schema_name IS NOT NULL
    AND CONTAINS(UPPER(s.schema_options), 'MANAGED ACCESS')
    AND s.owner_role = 'SRP_<% env %>_OWNER' AS passed
FROM all_names AS a
LEFT JOIN OPS.TMP_INFRA_SCHEMAS AS s ON a.schema_name = s.schema_name;

-- 5. Database owner and Time Travel retention (Standard edition maximum, spec 3.5).
SHOW DATABASES LIKE 'SRP\\_<% env %>';

INSERT INTO OPS.TMP_INFRA_CHECKS
SELECT
    'database_owner' AS check_name,
    "name" AS object_name,
    'SRP_<% env %>_OWNER' AS expected_value,
    "owner" AS actual_value,
    "owner" = 'SRP_<% env %>_OWNER' AS passed
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "name" = 'SRP_<% env %>';

SHOW PARAMETERS LIKE 'DATA_RETENTION_TIME_IN_DAYS' IN DATABASE SRP_<% env %>;

INSERT INTO OPS.TMP_INFRA_CHECKS
SELECT
    'database_retention_days' AS check_name,
    'SRP_<% env %>' AS object_name,
    '1' AS expected_value,
    "value" AS actual_value,
    "value" = '1' AS passed
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

-- 6. Future grants: SELECT on future tables (and views outside the ingest layer) for every
--    reading database role; none in SECURITY (spec 3.5).
CREATE OR REPLACE TEMPORARY TABLE OPS.TMP_INFRA_FUTURE_GRANTS (
    SCHEMA_NAME VARCHAR,
    PRIVILEGE VARCHAR,
    GRANT_ON VARCHAR,
    GRANTEE VARCHAR
);

EXECUTE IMMEDIATE $$
DECLARE
    schema_cursor CURSOR FOR SELECT schema_name FROM OPS.TMP_INFRA_SCHEMAS;
    current_schema_name VARCHAR;
BEGIN
    FOR s IN schema_cursor DO
        current_schema_name := s.schema_name;
        EXECUTE IMMEDIATE 'SHOW FUTURE GRANTS IN SCHEMA SRP_<% env %>.' || current_schema_name;
        INSERT INTO OPS.TMP_INFRA_FUTURE_GRANTS
        SELECT :current_schema_name, "privilege", "grant_on", SPLIT_PART("grantee_name", '.', -1)
        FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
    END FOR;
    RETURN 'future grants collected';
END;
$$;

INSERT INTO OPS.TMP_INFRA_CHECKS
WITH expected AS (
    SELECT
        COLUMN1 AS schema_name,
        COLUMN2 AS grantee,
        COLUMN3 AS grant_on
    FROM VALUES
        ('RAW', 'RAW_RW', 'TABLE'), ('RAW', 'RAW_R', 'TABLE'),
        ('CLEAN', 'RAW_RW', 'TABLE'), ('CLEAN', 'RAW_R', 'TABLE'),
        ('QUARANTINE', 'RAW_RW', 'TABLE'), ('QUARANTINE', 'RAW_R', 'TABLE'),
        ('OPS', 'RAW_RW', 'TABLE'), ('OPS', 'RAW_R', 'TABLE'),
        ('STAGING', 'ANALYTICS_RW', 'VIEW'), ('STAGING', 'ANALYTICS_R', 'VIEW'),
        ('INTERMEDIATE', 'ANALYTICS_RW', 'TABLE'), ('INTERMEDIATE', 'ANALYTICS_R', 'TABLE'),
        ('CORE', 'ANALYTICS_RW', 'TABLE'), ('CORE', 'ANALYTICS_R', 'TABLE'), ('CORE', 'MARTS_R', 'TABLE'),
        ('MARTS', 'ANALYTICS_RW', 'TABLE'), ('MARTS', 'ANALYTICS_R', 'TABLE'), ('MARTS', 'MARTS_R', 'TABLE'),
        ('MARTS', 'MARTS_R', 'VIEW'), ('MARTS', 'MARTS_R', 'DYNAMIC_TABLE'),
        ('MONITORING', 'ANALYTICS_RW', 'TABLE'), ('MONITORING', 'ANALYTICS_R', 'TABLE')
)

SELECT
    'future_select_grant' AS check_name,
    e.schema_name || ' ' || e.grant_on || ' -> ' || e.grantee AS object_name,
    'SELECT' AS expected_value,
    COALESCE(MAX(g.PRIVILEGE), 'missing') AS actual_value,
    COUNT(g.PRIVILEGE) > 0 AS passed
FROM expected AS e
LEFT JOIN OPS.TMP_INFRA_FUTURE_GRANTS AS g
    ON
        e.schema_name = g.SCHEMA_NAME
        AND e.grantee = g.GRANTEE
        AND REPLACE(g.GRANT_ON, ' ', '_') = e.grant_on
        AND g.PRIVILEGE = 'SELECT'
GROUP BY e.schema_name, e.grant_on, e.grantee
UNION ALL
SELECT
    'no_future_grants_in_security' AS check_name,
    'SECURITY' AS object_name,
    '0' AS expected_value,
    TO_VARCHAR(COUNT(*)) AS actual_value,
    COUNT(*) = 0 AS passed
FROM OPS.TMP_INFRA_FUTURE_GRANTS
WHERE SCHEMA_NAME = 'SECURITY'
UNION ALL
-- The ingestion role writes only through owner's rights procedures (platform review M4).
SELECT
    'raw_rw_has_no_future_write_grants' AS check_name,
    'RAW_RW' AS object_name,
    '0' AS expected_value,
    TO_VARCHAR(COUNT(*)) AS actual_value,
    COUNT(*) = 0 AS passed
FROM OPS.TMP_INFRA_FUTURE_GRANTS
WHERE GRANTEE = 'RAW_RW' AND PRIVILEGE IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')
UNION ALL
-- Owner's rights procedures are granted one by one in the migrations, never by schema.
SELECT
    'no_future_procedure_grants' AS check_name,
    'OPS' AS object_name,
    '0' AS expected_value,
    TO_VARCHAR(COUNT(*)) AS actual_value,
    COUNT(*) = 0 AS passed
FROM OPS.TMP_INFRA_FUTURE_GRANTS
WHERE GRANT_ON IN ('PROCEDURE', 'FUNCTION');

-- 6a. Who may call each owner's rights procedure. Everybody but the owner needs an explicit
--     USAGE grant; operator procedures (replay, retraction) have none.
EXECUTE IMMEDIATE $$
DECLARE
    procedure_cursor CURSOR FOR
        SELECT
            COLUMN1 AS signature,
            COLUMN2 AS expected_grantees
        FROM VALUES
            ('SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)', 'RAW_RW'),
            ('SP_LOAD_REFERENCE_DAILY()', 'RAW_RW'),
            ('SP_CDC_BILLING_EVENTS()', 'RAW_RW'),
            ('SP_CDC_PRODUCT_USAGE_EVENTS()', 'RAW_RW'),
            ('SP_RECORD_TASK_GRAPH_RUN(VARCHAR, VARCHAR, VARCHAR, VARCHAR)', 'RAW_RW'),
            ('SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)', 'none'),
            ('SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)', 'none');
    signature VARCHAR;
    expected_grantees VARCHAR;
    actual_grantees VARCHAR;
BEGIN
    FOR p IN procedure_cursor DO
        signature := p.signature;
        expected_grantees := p.expected_grantees;
        EXECUTE IMMEDIATE 'SHOW GRANTS ON PROCEDURE SRP_<% env %>.OPS.' || signature;
        SELECT COALESCE(NULLIF(LISTAGG(DISTINCT SPLIT_PART("grantee_name", '.', -1), ','), ''), 'none')
        INTO :actual_grantees
        FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
        WHERE "privilege" <> 'OWNERSHIP';
        INSERT INTO OPS.TMP_INFRA_CHECKS
        SELECT 'procedure_grantees', :signature, :expected_grantees, :actual_grantees,
            :expected_grantees = :actual_grantees;
    END FOR;
    RETURN 'procedure grants checked';
END;
$$;

INSERT INTO OPS.TMP_INFRA_CHECKS
WITH reviewed AS (
    SELECT COLUMN1 AS procedure_name
    FROM VALUES
        ('SP_LOAD_SOURCE'), ('SP_LOAD_REFERENCE_DAILY'), ('SP_CDC_BILLING_EVENTS'), ('SP_CDC_PRODUCT_USAGE_EVENTS'),
        ('SP_RECORD_TASK_GRAPH_RUN'), ('SP_RETRACT_EVENT'), ('SP_REPLAY_QUARANTINE')
)

SELECT
    'no_unreviewed_procedures' AS check_name,
    'OPS' AS object_name,
    'none' AS expected_value,
    COALESCE(NULLIF(LISTAGG(DISTINCT p.PROCEDURE_NAME, ','), ''), 'none') AS actual_value,
    COUNT(*) = 0 AS passed
FROM INFORMATION_SCHEMA.PROCEDURES AS p
LEFT JOIN reviewed AS r ON p.PROCEDURE_NAME = r.procedure_name
WHERE p.PROCEDURE_SCHEMA = 'OPS' AND r.procedure_name IS NULL;

-- 7. EXECUTE TASK only on the ingestion role; tasks owned by it and on the ingest warehouse.
EXECUTE IMMEDIATE $$
DECLARE
    role_cursor CURSOR FOR
        SELECT
            'SRP_<% env %>_' || COLUMN1 AS role_name,
            COLUMN2 AS should_have
        FROM VALUES ('INGEST', TRUE), ('TRANSFORMER', FALSE), ('ENGINEER', FALSE), ('ANALYST', FALSE);
    checked_role VARCHAR;
    should_have BOOLEAN;
    has_privilege BOOLEAN;
BEGIN
    FOR r IN role_cursor DO
        checked_role := r.role_name;
        should_have := r.should_have;
        BEGIN
            EXECUTE IMMEDIATE 'SHOW GRANTS TO ROLE ' || checked_role;
            SELECT COUNT_IF("privilege" = 'EXECUTE TASK' AND "granted_on" = 'ACCOUNT') > 0
            INTO :has_privilege
            FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
            INSERT INTO OPS.TMP_INFRA_CHECKS
            SELECT 'execute_task_privilege', :checked_role, TO_VARCHAR(:should_have), TO_VARCHAR(:has_privilege),
                :should_have = :has_privilege;
        EXCEPTION
            WHEN OTHER THEN
                INSERT INTO OPS.TMP_INFRA_CHECKS
                SELECT 'execute_task_privilege', :checked_role, TO_VARCHAR(:should_have),
                    'SKIPPED: ' || LEFT(:SQLERRM, 300), NULL;
        END;
    END FOR;
    RETURN 'execute task checked';
END;
$$;

SHOW TASKS IN SCHEMA SRP_<% env %>.OPS;

INSERT INTO OPS.TMP_INFRA_CHECKS
WITH expected AS (
    SELECT COLUMN1 AS task_name
    FROM VALUES
        ('T_INGEST_BILLING_ROOT'), ('T_CDC_BILLING'), ('T_FINALIZE_BILLING'), ('T_CDC_USAGE'),
        ('T_INGEST_REFERENCE_DAILY')
),

tasks AS (
    SELECT
        "name" AS task_name,
        "owner" AS owner_role,
        "warehouse" AS warehouse_name
    FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
)

SELECT
    'task_owner_and_warehouse' AS check_name,
    e.task_name AS object_name,
    'SRP_<% env %>_INGEST on SRP_<% env %>_INGEST_WH' AS expected_value,
    COALESCE(t.owner_role || ' on ' || t.warehouse_name, 'missing') AS actual_value,
    COALESCE(
        t.owner_role = 'SRP_<% env %>_INGEST' AND t.warehouse_name = 'SRP_<% env %>_INGEST_WH', FALSE
    ) AS passed
FROM expected AS e
LEFT JOIN tasks AS t ON e.task_name = t.task_name;

-- 8. Service users: never ACCOUNTADMIN or another administrator role (needs visibility of the
--    users, which SRP_<ENV>_OWNER normally lacks; skipped then).
EXECUTE IMMEDIATE $$
DECLARE
    user_cursor CURSOR FOR
        SELECT 'SRP_<% env %>_' || COLUMN1 AS user_name
        FROM VALUES ('TRANSFORM_SVC'), ('CI_SVC');
    checked_user VARCHAR;
    admin_roles VARCHAR;
BEGIN
    FOR u IN user_cursor DO
        checked_user := u.user_name;
        BEGIN
            EXECUTE IMMEDIATE 'SHOW GRANTS TO USER ' || checked_user;
            SELECT COALESCE(LISTAGG("role", ','), '')
            INTO :admin_roles
            FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
            WHERE "role" IN ('ACCOUNTADMIN', 'SECURITYADMIN', 'USERADMIN', 'SYSADMIN', 'ORGADMIN');
            INSERT INTO OPS.TMP_INFRA_CHECKS
            SELECT 'service_user_no_admin_roles', :checked_user, 'none', IFF(:admin_roles = '', 'none', :admin_roles),
                :admin_roles = '';
        EXCEPTION
            WHEN OTHER THEN
                INSERT INTO OPS.TMP_INFRA_CHECKS
                SELECT 'service_user_no_admin_roles', :checked_user, 'none', 'SKIPPED: ' || LEFT(:SQLERRM, 300), NULL;
        END;
    END FOR;
    RETURN 'service users checked';
END;
$$;

-- Report.
SELECT
    CHECK_NAME,
    OBJECT_NAME,
    EXPECTED,
    ACTUAL,
    PASSED,
    CASE WHEN PASSED THEN 'PASS' WHEN NOT PASSED THEN 'FAIL' ELSE 'SKIPPED' END AS outcome
FROM OPS.TMP_INFRA_CHECKS
ORDER BY PASSED NULLS LAST, CHECK_NAME, OBJECT_NAME;

-- Assertion: fail the run (non-zero exit of snow sql) when any check failed.
EXECUTE IMMEDIATE $$
DECLARE
    failed_checks INTEGER;
    infrastructure_invalid EXCEPTION (-20201, 'Infrastructure validation failed: rows with PASSED = FALSE above.');
BEGIN
    SELECT COUNT_IF(PASSED = FALSE) INTO :failed_checks FROM OPS.TMP_INFRA_CHECKS;
    IF (failed_checks > 0) THEN
        RAISE infrastructure_invalid;
    END IF;
    RETURN 'infrastructure validation passed (skipped checks are listed above)';
END;
$$;
