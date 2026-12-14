-- Verify that the dbt post-hook re-attached both policies after the last build, and test the
-- effect per role. Run after every dbt build on an Enterprise account.
-- Run: snow sql -f snowflake/security/03_verify_policy_attachments.sql -D env=DEV
USE ROLE SRP_SECURITY_ADMIN;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;

-- Expected: PII_STRING_MASK on CUSTOMER_NAME and CUSTOMER_REGION_RAP on REGION.
SELECT
    POLICY_NAME,
    POLICY_KIND,
    REF_ENTITY_NAME,
    REF_COLUMN_NAME,
    REF_ARG_COLUMN_NAMES,
    POLICY_STATUS
FROM
    TABLE(INFORMATION_SCHEMA.POLICY_REFERENCES(
        REF_ENTITY_NAME => 'SRP_<% env %>.MARTS.MART_ACCOUNT_HEALTH',
        REF_ENTITY_DOMAIN => 'table'
    ));

-- Expected: APPLY to SRP_<ENV>_TRANSFORMER on both policies, granted by SRP_<ENV>_OWNER (the
-- SECURITY schema is managed access, so the policy owner cannot grant on its own objects).
-- Expected rows: two, both granted_by SRP_<ENV>_OWNER.
SHOW GRANTS TO ROLE SRP_<% env %>_TRANSFORMER;
SELECT
    "privilege" AS privilege_name,
    "granted_on" AS granted_on,
    "name" AS object_name,
    "granted_by" AS granted_by
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
WHERE "privilege" = 'APPLY';

-- Effect as an analyst: only mapped regions, masked names.
USE ROLE SRP_<% env %>_ANALYST;
USE SECONDARY ROLES NONE;

SELECT
    REGION,
    COUNT(*) AS customers,
    COUNT_IF(CUSTOMER_NAME LIKE '***%') AS masked_names
FROM MARTS.MART_ACCOUNT_HEALTH
GROUP BY REGION
ORDER BY REGION;

-- Manual re-attachment when the post-hook did not run, as SRP_<ENV>_TRANSFORMER (owner of the
-- mart tables, holds APPLY on both policies from 01/02 and USAGE on SECURITY):
--   ALTER TABLE SRP_DEV.MARTS.MART_ACCOUNT_HEALTH MODIFY COLUMN CUSTOMER_NAME
--       SET MASKING POLICY SRP_DEV.SECURITY.PII_STRING_MASK FORCE;
--   ALTER TABLE SRP_DEV.MARTS.MART_ACCOUNT_HEALTH
--       ADD ROW ACCESS POLICY SRP_DEV.SECURITY.CUSTOMER_REGION_RAP ON (REGION);
