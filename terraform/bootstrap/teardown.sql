-- Reverses terraform/bootstrap/bootstrap.sql. Run manually by an administrator.
--
-- Prerequisites (in this order):
--  1. The snowflake/ SQL objects that live outside the environment databases are gone:
--     DROP INTEGRATION IF EXISTS SRP_<ENV>_GCS_NOTIFY_INT for every environment.
--  2. `terraform destroy` succeeded in terraform/envs/test and terraform/envs/dev.
--     Terraform cannot remove the role it runs as, so these steps stay manual.

USE ROLE ACCOUNTADMIN;

-- 1. Nothing from the platform may remain. Every query below should return no rows, apart
-- from SRP_PROVISIONER itself (and SRP_TERRAFORM_SVC if an old bootstrap created it).
-- Dropping a role that still owns objects silently transfers them to the role running
-- DROP ROLE, so check first.
SHOW DATABASES LIKE 'SRP%';
SHOW WAREHOUSES LIKE 'SRP%';
SHOW RESOURCE MONITORS LIKE 'SRP%';
SHOW INTEGRATIONS LIKE 'SRP%';
SHOW ROLES LIKE 'SRP%';
SHOW USERS LIKE 'SRP%';

-- 2. Remove the account privileges, then the role (DROP ROLE also removes its grants to the
-- named administrators).
REVOKE MANAGE GRANTS ON ACCOUNT FROM ROLE SRP_PROVISIONER;
REVOKE CREATE INTEGRATION ON ACCOUNT FROM ROLE SRP_PROVISIONER;
REVOKE CREATE USER ON ACCOUNT FROM ROLE SRP_PROVISIONER;
REVOKE CREATE ROLE ON ACCOUNT FROM ROLE SRP_PROVISIONER;
REVOKE CREATE WAREHOUSE ON ACCOUNT FROM ROLE SRP_PROVISIONER;
REVOKE CREATE DATABASE ON ACCOUNT FROM ROLE SRP_PROVISIONER;

USE ROLE USERADMIN;

-- Only exists if an earlier bootstrap version created the key-pair Terraform user.
DROP USER IF EXISTS SRP_TERRAFORM_SVC;
DROP ROLE IF EXISTS SRP_PROVISIONER;

-- 3. Optional objects, only if they were created.
-- DROP ROLE IF EXISTS SRP_SECURITY_ADMIN;
-- USE ROLE ACCOUNTADMIN;
-- ALTER ACCOUNT UNSET RESOURCE_MONITOR;
-- DROP RESOURCE MONITOR IF EXISTS SRP_ACCOUNT_RM;
-- After ALTER USER ... UNSET NETWORK_POLICY / UNSET AUTHENTICATION POLICY on the admins:
-- DROP NETWORK POLICY IF EXISTS SRP_ADMIN_NP;
-- DROP AUTHENTICATION POLICY IF EXISTS <admin_db>.<admin_schema>.SRP_ADMIN_AUTH;
