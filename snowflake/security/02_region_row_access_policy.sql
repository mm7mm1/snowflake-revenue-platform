-- Row access policy by customer region, driven by a mapping table (Enterprise edition).
-- Interface: <DB>.SECURITY.CUSTOMER_REGION_RAP(REGION VARCHAR), attached by the dbt post-hook
-- to MARTS.MART_ACCOUNT_HEALTH.REGION.
-- Run: snow sql -f snowflake/security/02_region_row_access_policy.sql -D env=DEV
--
-- A role sees a row when the mapping table grants it the row's region or '*'. IS_ROLE_IN_SESSION
-- with the mapped role name covers inherited and secondary roles, so mapping SRP_<ENV>_ANALYST
-- also covers engineers (ANALYST is granted to ENGINEER). Rows with region UNKNOWN (no CRM data)
-- are visible only through '*'. The policy body runs with the policy owner's rights, so readers
-- need no privilege on the mapping table.
USE ROLE SRP_SECURITY_ADMIN;
USE DATABASE SRP_<% env %>;

CREATE TABLE IF NOT EXISTS SECURITY.REGION_ACCESS_MAP (
    ROLE_NAME VARCHAR NOT NULL COMMENT 'Account role name, upper case.',
    REGION VARCHAR NOT NULL COMMENT 'NA | EMEA | APAC | LATAM | UNKNOWN, or * for all regions.',
    CONSTRAINT PK_REGION_ACCESS_MAP PRIMARY KEY (ROLE_NAME, REGION) NOT ENFORCED
)
COMMENT = 'Role -> region entitlements read by SECURITY.CUSTOMER_REGION_RAP.';

-- Pipeline and engineering roles see every region; the analyst entry is an example to adapt.
MERGE INTO SECURITY.REGION_ACCESS_MAP AS tgt
USING (
    SELECT
        COLUMN1 AS role_name,
        COLUMN2 AS region
    FROM VALUES
        ('SRP_<% env %>_OWNER', '*'),
        ('SRP_<% env %>_TRANSFORMER', '*'),
        ('SRP_<% env %>_ENGINEER', '*'),
        ('SRP_<% env %>_ANALYST', 'EMEA')
) AS src
    ON tgt.ROLE_NAME = src.role_name AND tgt.REGION = src.region
WHEN NOT MATCHED THEN INSERT (ROLE_NAME, REGION) VALUES (src.role_name, src.region);

-- The mapping columns are renamed in a derived table: an unqualified REGION inside the subquery
-- would otherwise bind to the mapping table's column instead of the policy argument.
-- sqlfluff reads the policy signature as a function call (LT01) and the policy argument REGION as
-- an unqualified column (RF03); both are false positives here.
-- noqa: disable=LT01,RF03
CREATE ROW ACCESS POLICY IF NOT EXISTS SECURITY.CUSTOMER_REGION_RAP AS (REGION VARCHAR) RETURNS BOOLEAN ->
EXISTS (
    SELECT 1
    FROM (
        SELECT
            ROLE_NAME AS mapped_role,
            REGION AS mapped_region
        FROM SECURITY.REGION_ACCESS_MAP
    ) AS m
    WHERE
        IS_ROLE_IN_SESSION(m.mapped_role)
        AND (m.mapped_region = '*' OR m.mapped_region = REGION)
)
COMMENT = 'Rows visible when SECURITY.REGION_ACCESS_MAP grants a role in session the region or *.';
-- noqa: enable=LT01,RF03

-- Granted by the schema owner: SECURITY is a managed access schema (see 01_pii_masking_policy.sql).
USE ROLE SRP_<% env %>_OWNER;
GRANT USAGE ON SCHEMA SECURITY TO ROLE SRP_<% env %>_TRANSFORMER;
GRANT APPLY ON ROW ACCESS POLICY SECURITY.CUSTOMER_REGION_RAP TO ROLE SRP_<% env %>_TRANSFORMER;

USE ROLE SRP_SECURITY_ADMIN;

DESCRIBE ROW ACCESS POLICY SECURITY.CUSTOMER_REGION_RAP;
