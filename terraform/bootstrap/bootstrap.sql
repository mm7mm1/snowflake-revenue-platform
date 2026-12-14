-- One-time account bootstrap for the Snowflake revenue platform.
--
-- Run manually by an administrator who holds ACCOUNTADMIN, before the first
-- `terraform apply`. It is the only place outside the resource monitor provider alias
-- where an administrator role is used: every environment object is then created by
-- Terraform as SRP_PROVISIONER, and workloads run as the per-environment roles
-- SRP_<ENV>_INGEST / SRP_<ENV>_TRANSFORMER / SRP_<ENV>_ANALYST. Routine workloads never
-- need ACCOUNTADMIN because nothing they do is account-scoped: loading, CDC, dbt and
-- queries only touch objects inside their own environment database and warehouse.
--
-- Idempotent: safe to re-run. Replace the placeholder public key first; the statement
-- fails on the placeholder, which prevents creating a user without a usable credential.
-- Reverse with terraform/bootstrap/teardown.sql.

-- 1. Provisioning role and Terraform service user. USERADMIN owns users and roles.
USE ROLE USERADMIN;

CREATE ROLE IF NOT EXISTS SRP_PROVISIONER COMMENT = 'Terraform provisioning role (terraform/bootstrap).';

-- TYPE = SERVICE: no password, no MFA prompt, no Snowsight login. Key-pair only.
-- No secondary roles, so a Terraform session can only act as SRP_PROVISIONER.
CREATE USER IF NOT EXISTS SRP_TERRAFORM_SVC
    TYPE = SERVICE
    DEFAULT_ROLE = SRP_PROVISIONER
    DEFAULT_SECONDARY_ROLES = ()
    RSA_PUBLIC_KEY = '<terraform-public-key-body-without-pem-header>'
    COMMENT = 'Terraform service user for the Snowflake revenue platform.';

-- 2. Role hierarchy. SRP_PROVISIONER rolls up to SECURITYADMIN rather than SYSADMIN
-- because it holds MANAGE GRANTS: under SYSADMIN it would hand MANAGE GRANTS to every
-- SYSADMIN user. SECURITYADMIN already has MANAGE GRANTS, so nothing is escalated.
-- Environment objects still reach SYSADMIN through SRP_<ENV>_OWNER (granted by Terraform).
USE ROLE SECURITYADMIN;

GRANT ROLE SRP_PROVISIONER TO ROLE SECURITYADMIN;
GRANT ROLE SRP_PROVISIONER TO USER SRP_TERRAFORM_SVC;

-- 3. Account privileges, each needed by a Terraform resource.
USE ROLE ACCOUNTADMIN;

-- snowflake_database: one database per environment (SRP_DEV, SRP_TEST).
GRANT CREATE DATABASE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_warehouse: three warehouses per environment.
GRANT CREATE WAREHOUSE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_account_role: functional roles SRP_<ENV>_*. (Database roles only need
-- ownership of the database, which the provisioner has through SRP_<ENV>_OWNER.)
GRANT CREATE ROLE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_service_user: SRP_<ENV>_TRANSFORM_SVC and the optional SRP_<ENV>_CI_SVC.
GRANT CREATE USER ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_storage_integration_gcs (Terraform) and the GCS notification integration
-- (created by the snowflake/ SQL while using this role).
GRANT CREATE INTEGRATION ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- MANAGE GRANTS is required because:
--  a) all schemas use managed access and are owned by SRP_<ENV>_OWNER; only the schema
--     owner or a MANAGE GRANTS role may grant on objects in them, including future grants;
--  b) EXECUTE TASK is an account privilege, and granting it to SRP_<ENV>_INGEST needs
--     MANAGE GRANTS;
--  c) the provider transfers ownership back to the provisioner when an ownership grant
--     is destroyed, which also needs MANAGE GRANTS.
GRANT MANAGE GRANTS ON ACCOUNT TO ROLE SRP_PROVISIONER;

-- Not granted on purpose: anything for resource monitors (Snowflake allows only
-- ACCOUNTADMIN to create them and assign warehouses, so Terraform manages them through
-- the separately authenticated account_admin provider alias); EXECUTE MANAGED TASK
-- (serverless tasks would escape the resource monitor); CREATE NETWORK POLICY,
-- CREATE SHARE, IMPORTED PRIVILEGES on the SNOWFLAKE database.

-- 4. Optional, recommended: restrict where the Terraform user can connect from.
-- CREATE NETWORK POLICY SRP_TERRAFORM_NP ALLOWED_IP_LIST = ('<operator-egress-cidr>');
-- ALTER USER SRP_TERRAFORM_SVC SET NETWORK_POLICY = SRP_TERRAFORM_NP;

-- 5. Optional (Enterprise edition): central policy administration for the SECURITY
-- schema. Pass the role name to Terraform as security_admin_role_name.
-- USE ROLE USERADMIN;
-- CREATE ROLE IF NOT EXISTS SRP_SECURITY_ADMIN COMMENT = 'Masking and row access policies.';
-- USE ROLE SECURITYADMIN;
-- GRANT ROLE SRP_SECURITY_ADMIN TO ROLE SECURITYADMIN;
-- USE ROLE ACCOUNTADMIN;
-- GRANT APPLY MASKING POLICY ON ACCOUNT TO ROLE SRP_SECURITY_ADMIN;
-- GRANT APPLY ROW ACCESS POLICY ON ACCOUNT TO ROLE SRP_SECURITY_ADMIN;

-- 6. Optional backstop for an account dedicated to this project only. An account-level
-- monitor caps every warehouse in the account, so do not use it in a shared account.
-- Serverless features (Snowpipe, serverless tasks) are not covered by any resource
-- monitor; use a budget for them.
-- CREATE RESOURCE MONITOR SRP_ACCOUNT_RM
--     WITH CREDIT_QUOTA = 40
--     TRIGGERS ON 90 PERCENT DO NOTIFY
--              ON 100 PERCENT DO SUSPEND;
-- ALTER ACCOUNT SET RESOURCE_MONITOR = SRP_ACCOUNT_RM;

-- 7. Verification.
SHOW GRANTS TO ROLE SRP_PROVISIONER;
SHOW GRANTS OF ROLE SRP_PROVISIONER;
DESCRIBE USER SRP_TERRAFORM_SVC;
