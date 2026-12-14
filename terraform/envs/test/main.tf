locals {
  environment = "test"
}

module "snowflake_environment" {
  source = "../../modules/snowflake_environment"

  providers = {
    snowflake               = snowflake
    snowflake.account_admin = snowflake.account_admin
  }

  environment                    = local.environment
  data_retention_time_in_days    = var.data_retention_time_in_days
  warehouse_sizes                = var.warehouse_sizes
  manage_resource_monitor        = var.manage_resource_monitor
  monthly_credit_quota           = var.monthly_credit_quota
  resource_monitor_notify_users  = var.resource_monitor_notify_users
  engineer_can_operate_ingestion = var.engineer_can_operate_ingestion
  enterprise_features_enabled    = var.enterprise_features_enabled
  security_admin_role_name       = var.security_admin_role_name
  transform_svc_rsa_public_key   = var.transform_svc_rsa_public_key
  transform_svc_rsa_public_key_2 = var.transform_svc_rsa_public_key_2
  service_user_network_policy    = var.service_user_network_policy
  ci_oidc_subject                = var.ci_oidc_subject
  ci_oidc_audiences              = var.ci_oidc_audiences
  ci_granted_roles               = var.ci_granted_roles
  engineer_users                 = var.engineer_users
  analyst_users                  = var.analyst_users
}

module "gcs_landing" {
  source = "../../modules/gcs_landing"

  providers = {
    google    = google
    snowflake = snowflake
  }

  environment                  = local.environment
  project_id                   = var.gcp_project_id
  location                     = upper(var.gcp_region)
  stage_owner_role_name        = module.snowflake_environment.account_role_names["OWNER"]
  notification_service_account = var.notification_service_account
  force_destroy                = var.landing_bucket_force_destroy
  loader_role_version          = var.gcs_loader_role_version
}
