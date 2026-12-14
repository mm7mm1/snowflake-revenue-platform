-- Standard edition alternative to masking: a secure view that exposes pseudonymised CRM data.
-- Run: snow sql -f snowflake/security/05_standard_edition_alternative.sql -D env=DEV
-- Without masking policies the protection is structural: readers get a view without clear-text
-- PII and no access to the base table. SECURE hides the view text and blocks optimizer
-- shortcuts that could leak filtered rows. Conditional clear text uses an existing role, since
-- SRP_<ENV>_PII_READER is created only on Enterprise.
-- The view is owned by SRP_<ENV>_OWNER, which owns RAW.CRM_ACCOUNTS, so readers need no grant
-- on RAW. SECURITY is a managed access schema: only its owner (OWNER) can grant on the view.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE SECURE VIEW SECURITY.V_CRM_ACCOUNTS_PSEUDONYMISED
COMMENT = 'CRM accounts without clear-text owner email (Standard edition PII alternative).'
AS
SELECT
    ACCOUNT_ID,
    ACCOUNT_NAME,
    BILLING_CUSTOMER_ID,
    SEGMENT,
    INDUSTRY,
    COUNTRY_CODE,
    REGION,
    SHA2(LOWER(TRIM(OWNER_EMAIL)), 256) AS owner_email_sha256,
    SPLIT_PART(OWNER_EMAIL, '@', -1) AS owner_email_domain,
    IFF(IS_ROLE_IN_SESSION('SRP_<% env %>_ENGINEER'), OWNER_EMAIL, NULL) AS owner_email_engineer_only,
    IS_DELETED,
    MODIFIED_AT
FROM RAW.CRM_ACCOUNTS;

-- Grant deliberately per consumer; nothing reads SECURITY through future grants.
-- GRANT USAGE ON SCHEMA SECURITY TO ROLE SRP_DEV_ANALYST;
-- GRANT SELECT ON VIEW SECURITY.V_CRM_ACCOUNTS_PSEUDONYMISED TO ROLE SRP_DEV_ANALYST;

SELECT COUNT(*) AS accounts
FROM SECURITY.V_CRM_ACCOUNTS_PSEUDONYMISED;
