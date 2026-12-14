# Values the versioned SQL in snowflake/ needs (stage URL, integration names,
# subscription path) plus the names dbt and the app connect with.

output "database_name" {
  value = module.snowflake_environment.database_name
}

output "warehouse_names" {
  value = module.snowflake_environment.warehouse_names
}

output "account_role_names" {
  value = module.snowflake_environment.account_role_names
}

output "database_role_names" {
  value = module.snowflake_environment.database_role_names
}

output "resource_monitor_name" {
  value = module.snowflake_environment.resource_monitor_name
}

output "transform_service_user_name" {
  value = module.snowflake_environment.transform_service_user_name
}

output "ci_service_user_name" {
  value = module.snowflake_environment.ci_service_user_name
}

output "landing_bucket_name" {
  value = module.gcs_landing.bucket_name
}

output "landing_url" {
  value = module.gcs_landing.landing_url
}

output "storage_integration_name" {
  value = module.gcs_landing.storage_integration_name
}

output "storage_integration_service_account" {
  value = module.gcs_landing.storage_integration_service_account
}

output "notification_integration_name" {
  description = "Created by the snowflake/ SQL, not by Terraform (preview resource)."
  value       = "SRP_${upper(local.environment)}_GCS_NOTIFY_INT"
}

output "pubsub_subscription_name" {
  description = "GCP_PUBSUB_SUBSCRIPTION_NAME for CREATE NOTIFICATION INTEGRATION."
  value       = module.gcs_landing.pubsub_subscription_name
}
