# The storage integration is an account-level security object, so it stays owned by
# the provisioner: an environment owner must not be able to widen
# STORAGE_ALLOWED_LOCATIONS.
resource "snowflake_storage_integration_gcs" "landing" {
  name                      = local.storage_integration_name
  enabled                   = true
  storage_allowed_locations = [local.landing_url]
  comment                   = "Read-only access to ${local.landing_url} for RAW.LANDING_STAGE."
}

# Creating a stage that references the integration requires USAGE on it; loading through
# the stage only requires USAGE on the stage.
resource "snowflake_grant_privileges_to_account_role" "integration_usage" {
  account_role_name = var.stage_owner_role_name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "INTEGRATION"
    object_name = format("\"%s\"", snowflake_storage_integration_gcs.landing.name)
  }
}
