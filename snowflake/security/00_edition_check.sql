-- Edition check before applying anything in snowflake/security/ (Enterprise features).
-- Run: snow sql -f snowflake/security/00_edition_check.sql -D env=DEV
-- Masking policies, row access policies, data classification and Time Travel beyond 1 day
-- need Enterprise edition or higher. On Standard, use 05_standard_edition_alternative.sql.
--
-- Authoritative source (ORGADMIN only; the "edition" column):
--   USE ROLE ORGADMIN;
--   SHOW ORGANIZATION ACCOUNTS;
-- Without ORGADMIN the probe below creates and drops a throwaway masking policy. It needs
-- SRP_SECURITY_ADMIN with CREATE MASKING POLICY on SECURITY, which Terraform grants only when
-- enterprise_features_enabled = true; an "insufficient privileges" answer therefore says
-- nothing about the edition.
USE ROLE SRP_SECURITY_ADMIN;
USE DATABASE SRP_<% env %>;

EXECUTE IMMEDIATE $$
BEGIN
    CREATE MASKING POLICY SECURITY.EDITION_PROBE_MASK AS (VAL VARCHAR) RETURNS VARCHAR -> VAL;
    DROP MASKING POLICY SECURITY.EDITION_PROBE_MASK;
    RETURN 'ENTERPRISE_FEATURES_AVAILABLE: masking policy created and dropped';
EXCEPTION
    WHEN OTHER THEN
        RETURN 'PROBE_FAILED (Standard edition or missing privilege): ' || SQLERRM;
END;
$$;

-- Time Travel ceiling actually configured on the database (Standard: at most 1).
SHOW PARAMETERS LIKE 'DATA_RETENTION_TIME_IN_DAYS' IN DATABASE SRP_<% env %>;
