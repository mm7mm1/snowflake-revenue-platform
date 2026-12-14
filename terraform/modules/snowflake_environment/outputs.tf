output "database_name" {
  description = "Environment database (SRP_<ENV>)."
  value       = snowflake_database.this.name
}

output "schema_names" {
  description = "Schema key -> schema name."
  value       = { for k, s in snowflake_schema.this : k => s.name }
}

output "warehouse_names" {
  description = "Warehouse key (INGEST, TRANSFORM, ANALYTICS) -> warehouse name."
  value       = { for k, w in snowflake_warehouse.this : k => w.name }
}

output "account_role_names" {
  description = "Functional role key -> account role name."
  value       = { for k, r in snowflake_account_role.this : k => r.name }
}

output "database_role_names" {
  description = "Access role key -> fully qualified database role name."
  value       = { for k in keys(snowflake_database_role.this) : k => local.database_role_fqn[k] }
}

output "resource_monitor_name" {
  description = "Warehouse resource monitor, or null when managed outside Terraform."
  value       = var.manage_resource_monitor ? snowflake_resource_monitor.this[0].name : null
}

output "transform_service_user_name" {
  description = "dbt service user."
  value       = snowflake_service_user.transform.name
}

output "ci_service_user_name" {
  description = "CI service user, or null when ci_oidc_subject is not set."
  value       = var.ci_oidc_subject == null ? null : snowflake_service_user.ci[0].name
}
