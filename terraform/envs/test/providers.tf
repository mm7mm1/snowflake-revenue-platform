# Default configuration: the Terraform service user with key-pair (JWT) authentication.
# The private key comes only from the environment (SNOWFLAKE_PRIVATE_KEY and, if it is
# encrypted, SNOWFLAKE_PRIVATE_KEY_PASSPHRASE); it is never written to a file here.
provider "snowflake" {
  organization_name        = var.snowflake_organization_name
  account_name             = var.snowflake_account_name
  user                     = var.snowflake_provisioner_user
  role                     = "SRP_PROVISIONER"
  authenticator            = "SNOWFLAKE_JWT"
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
