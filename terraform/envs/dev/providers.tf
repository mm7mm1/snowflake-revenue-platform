# Default configuration: a named administrator using SRP_PROVISIONER, authenticated
# interactively (SSO in the browser, or password + MFA). SRP_PROVISIONER can create
# databases, warehouses, roles, users and integrations and holds MANAGE GRANTS, so it is a
# privileged admin role: it is not given to a service user with a stored key, and Terraform
# for Snowflake is not run from CI. No credential is read from files or variables here.
provider "snowflake" {
  organization_name        = var.snowflake_organization_name
  account_name             = var.snowflake_account_name
  user                     = var.snowflake_provisioner_user
  role                     = "SRP_PROVISIONER"
  authenticator            = var.snowflake_provisioner_authenticator
  preview_features_enabled = []
}

# Used only for the resource monitor and its warehouse assignment, which Snowflake
# restricts to ACCOUNTADMIN. It authenticates an administrator interactively (SSO or
# password + MFA), so no ACCOUNTADMIN credential is stored for Terraform.
provider "snowflake" {
  alias = "account_admin"

  organization_name        = var.snowflake_organization_name
  account_name             = var.snowflake_account_name
  user                     = var.snowflake_account_admin_user
  role                     = "ACCOUNTADMIN"
  authenticator            = var.snowflake_account_admin_authenticator
  preview_features_enabled = []
}

# Application Default Credentials (gcloud auth application-default login or workload
# identity); no key files.
provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
}
