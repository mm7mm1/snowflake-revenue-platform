resource "snowflake_database" "this" {
  name                           = local.database_name
  comment                        = "Snowflake revenue platform, ${var.environment} environment."
  data_retention_time_in_days    = var.data_retention_time_in_days
  drop_public_schema_on_creation = true
}

resource "snowflake_schema" "this" {
  for_each = local.schemas

  database            = snowflake_database.this.name
  name                = each.key
  comment             = each.value
  with_managed_access = "true"
}

# Objects are created by the provisioner and then handed to SRP_<ENV>_OWNER, so the
# environment is administered through its own role rather than the platform role.
# The provisioner keeps control through the OWNER -> provisioner grant in roles.tf.
resource "snowflake_grant_ownership" "database" {
  account_role_name   = snowflake_account_role.this["OWNER"].name
  outbound_privileges = "COPY"

  on {
    object_type = "DATABASE"
    object_name = local.database_fqn
  }

  depends_on = [
    snowflake_database.this,
    snowflake_grant_account_role.owner_to_external,
  ]
}

resource "snowflake_grant_ownership" "schema" {
  for_each = local.schemas

  account_role_name   = snowflake_account_role.this["OWNER"].name
  outbound_privileges = "COPY"

  on {
    object_type = "SCHEMA"
    object_name = local.schema_fqn[each.key]
  }

  depends_on = [
    snowflake_schema.this,
    snowflake_grant_ownership.database,
  ]
}
