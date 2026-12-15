-- One-time account bootstrap for the Snowflake revenue platform.
--
-- Run manually by an administrator who holds ACCOUNTADMIN, before the first
-- `terraform apply`. Every environment object is then created by Terraform as
-- SRP_PROVISIONER, and workloads run as the per-environment roles SRP_<ENV>_INGEST /
-- SRP_<ENV>_TRANSFORMER / SRP_<ENV>_ANALYST, which never need an administrator role.
--
-- SRP_PROVISIONER is a privileged administrator role, not a least-privilege one: it can
-- create databases, warehouses, roles, users and integrations and holds MANAGE GRANTS, so it
-- can grant itself or anyone access to any object in the account. It is therefore granted
-- only to named administrators (TYPE = PERSON, signing in with SSO or password + MFA) who run
-- Terraform interactively from their workstation. There is no Terraform service user and no
-- stored key; Terraform for Snowflake does not run in CI.
--
-- Idempotent: safe to re-run. Replace the <platform-admin-user> placeholders first; the GRANT
-- fails on a placeholder, which prevents a half-configured bootstrap.
-- Reverse with terraform/bootstrap/teardown.sql.

-- 1. Provisioning role. USERADMIN owns roles.
USE ROLE USERADMIN;

CREATE ROLE IF NOT EXISTS SRP_PROVISIONER
COMMENT = 'Privileged platform administration role for Terraform, used interactively by named administrators (terraform/bootstrap).';

-- 2. Role hierarchy and holders. SRP_PROVISIONER rolls up to SECURITYADMIN rather than
-- SYSADMIN because it holds MANAGE GRANTS: under SYSADMIN it would hand MANAGE GRANTS to every
-- SYSADMIN user. SECURITYADMIN already has MANAGE GRANTS, so nothing is escalated.
-- Environment objects still reach SYSADMIN through SRP_<ENV>_OWNER (granted by Terraform).
USE ROLE SECURITYADMIN;

GRANT ROLE SRP_PROVISIONER TO ROLE SECURITYADMIN;
-- One line per administrator who runs Terraform. Keep the list short; review it with the
-- other admin role holders. Terraform takes the user name from snowflake_provisioner_user.
GRANT ROLE SRP_PROVISIONER TO USER "<platform-admin-user>";

-- Earlier versions of this file created a key-pair service user for Terraform. Once the
-- tfvars name a person instead, remove it:
-- USE ROLE USERADMIN;
-- DROP USER IF EXISTS SRP_TERRAFORM_SVC;

-- 3. Account privileges, each needed by a Terraform resource.
USE ROLE ACCOUNTADMIN;

-- snowflake_database: one database per environment (SRP_DEV, SRP_TEST).
GRANT CREATE DATABASE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_warehouse: three warehouses per environment.
GRANT CREATE WAREHOUSE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_account_role: functional roles SRP_<ENV>_*. (Database roles only need
-- ownership of the database, which the provisioner has through SRP_<ENV>_OWNER.)
GRANT CREATE ROLE ON ACCOUNT TO ROLE SRP_PROVISIONER;
-- snowflake_service_user: SRP_<ENV>_TRANSFORM_SVC and the optional SRP_<ENV>_CI_SVC
-- (the only service users; both get workload roles, never SRP_PROVISIONER).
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

-- 4. Recommended: constrain how and from where the provisioner holders sign in. A stolen
-- session of a SRP_PROVISIONER holder is an account-wide compromise, so treat these users like
-- ACCOUNTADMIN holders. Adjust to the account's identity setup before running.
-- a) Network policy: only the administrators' egress addresses (VPN or office).
--    https://docs.snowflake.com/en/sql-reference/sql/create-network-policy
-- USE ROLE SECURITYADMIN;
-- CREATE NETWORK POLICY IF NOT EXISTS SRP_ADMIN_NP ALLOWED_IP_LIST = ('<admin-egress-cidr>');
-- ALTER USER "<platform-admin-user>" SET NETWORK_POLICY = SRP_ADMIN_NP;
-- b) Authentication policy: SSO (SAML) or password with MFA enrolment; no key pair or
--    programmatic token. An authentication policy lives in a schema; any admin-owned schema
--    outside the environment databases works.
--    https://docs.snowflake.com/en/sql-reference/sql/create-authentication-policy
-- CREATE AUTHENTICATION POLICY <admin_db>.<admin_schema>.SRP_ADMIN_AUTH
--     AUTHENTICATION_METHODS = ('SAML', 'PASSWORD')
--     MFA_ENROLLMENT = REQUIRED
--     COMMENT = 'Holders of SRP_PROVISIONER: interactive sign-in only.';
-- ALTER USER "<platform-admin-user>" SET AUTHENTICATION POLICY <admin_db>.<admin_schema>.SRP_ADMIN_AUTH;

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

-- 7. Verification: SHOW GRANTS OF ROLE must list SECURITYADMIN and only the named
-- administrators; no service user.
SHOW GRANTS TO ROLE SRP_PROVISIONER;
SHOW GRANTS OF ROLE SRP_PROVISIONER;
