-- Sensitive data classification (Enterprise edition), read-only: auto_tag is false, so the
-- result is a report and no tag is set. Re-run after schema changes in CORE and MARTS.
-- Run: snow sql -f snowflake/security/04_data_classification.sql -D env=DEV
-- SYSTEM$CLASSIFY samples the table (sample_count rows) on the session warehouse; it needs
-- SELECT on the table. Snowflake also offers automatic classification with classification
-- profiles; that would be account configuration and is not used here.
USE ROLE SRP_<% env %>_ENGINEER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_ANALYTICS_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:security:classify';

CALL SYSTEM$CLASSIFY('SRP_<% env %>.CORE.DIM_CUSTOMER', { 'sample_count': 1000, 'auto_tag': FALSE });

CALL SYSTEM$CLASSIFY('SRP_<% env %>.MARTS.MART_ACCOUNT_HEALTH', { 'sample_count': 1000, 'auto_tag': FALSE });

-- Compare the semantic categories (NAME, EMAIL, ...) with the PII columns documented in the dbt
-- YAML (dim_customer.customer_name, billing email; mart_account_health.customer_name). A PII
-- column without a masking policy is a finding for docs/security-rbac.md.
