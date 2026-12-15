-- Masking policy for PII strings (Enterprise edition). Name and signature are an interface:
-- dbt attaches <DB>.SECURITY.PII_STRING_MASK in a post-hook (dbt/macros/snowflake_session.sql,
-- apply_enterprise_policies) because CREATE OR REPLACE of a model drops policy attachments.
-- Run: snow sql -f snowflake/security/01_pii_masking_policy.sql -D env=DEV
-- Prerequisites: 00_edition_check.sql succeeded; SRP_<ENV>_PII_READER exists
-- (enterprise_features_enabled = true).
--
-- IS_ROLE_IN_SESSION covers the primary role, secondary roles and inherited roles.
-- SRP_<ENV>_PII_READER is deliberately outside the role hierarchy (docs/security-rbac.md), so
-- SYSADMIN and OWNER sessions see masked values unless the user activates the role.
-- Emails keep their domain so that analysts can still group by it.
USE ROLE SRP_SECURITY_ADMIN;
USE DATABASE SRP_<% env %>;

-- CREATE OR REPLACE is refused while the policy is attached, so the body is (re)set with ALTER.
-- noqa: disable=LT01
CREATE MASKING POLICY IF NOT EXISTS SECURITY.PII_STRING_MASK AS (VAL VARCHAR) RETURNS VARCHAR ->
VAL
COMMENT = 'PII strings: clear text only for SRP_<% env %>_PII_READER in session.';
-- noqa: enable=LT01

ALTER MASKING POLICY SECURITY.PII_STRING_MASK SET BODY ->
CASE
    WHEN VAL IS NULL THEN NULL
    WHEN IS_ROLE_IN_SESSION('SRP_<% env %>_PII_READER') THEN VAL
    WHEN CONTAINS(VAL, '@') THEN '***@' || SPLIT_PART(VAL, '@', -1)
    ELSE '***MASKED***'
END;

-- The dbt service role owns the mart tables and attaches the policy after each rebuild. APPLY
-- on this one policy is narrower than the account-wide APPLY MASKING POLICY privilege; USAGE on
-- the schema is needed to reference the policy and exposes no table (no SELECT is granted).
-- SECURITY is a managed access schema owned by SRP_<ENV>_OWNER: only the schema owner (or a
-- role with MANAGE GRANTS) can grant privileges on objects in it, so the policy owner
-- (SRP_SECURITY_ADMIN) cannot issue this grant itself.
-- https://docs.snowflake.com/en/user-guide/security-access-control-configure#creating-managed-access-schemas
USE ROLE SRP_<% env %>_OWNER;
GRANT USAGE ON SCHEMA SECURITY TO ROLE SRP_<% env %>_TRANSFORMER;
GRANT APPLY ON MASKING POLICY SECURITY.PII_STRING_MASK TO ROLE SRP_<% env %>_TRANSFORMER;

USE ROLE SRP_SECURITY_ADMIN;

DESCRIBE MASKING POLICY SECURITY.PII_STRING_MASK;
