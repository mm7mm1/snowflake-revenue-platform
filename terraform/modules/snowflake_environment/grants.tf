# All privilege grants are made after the ownership transfers so that the grants in the
# managed access schemas are issued against their final owner and are revoked before the
# ownership is handed back on destroy.

resource "snowflake_grant_privileges_to_database_role" "database_usage" {
  for_each = local.database_roles

  database_role_name = local.database_role_fqn[each.key]
  privileges         = ["USAGE"]
  on_database        = local.database_fqn

  depends_on = [snowflake_database_role.this]
}

resource "snowflake_grant_privileges_to_database_role" "schema" {
  for_each = local.schema_grants

  database_role_name = local.database_role_fqn[each.value.database_role]
  privileges         = each.value.privileges

  on_schema {
    schema_name = local.schema_fqn[each.value.schema]
  }

  depends_on = [snowflake_database_role.this, snowflake_grant_ownership.schema]
}

resource "snowflake_grant_privileges_to_database_role" "future_objects" {
  for_each = local.object_grants

  database_role_name = local.database_role_fqn[each.value.database_role]
  privileges         = each.value.privileges

  on_schema_object {
    future {
      object_type_plural = each.value.type
      in_schema          = local.schema_fqn[each.value.schema]
    }
  }

  depends_on = [snowflake_database_role.this, snowflake_grant_ownership.schema]
}

# Covers objects that already exist when a grant is (re)created, e.g. after a database
# role is replaced. Without always_apply this runs once at creation and does not drift.
resource "snowflake_grant_privileges_to_database_role" "existing_objects" {
  for_each = local.object_grants

  database_role_name = local.database_role_fqn[each.value.database_role]
  privileges         = each.value.privileges

  on_schema_object {
    all {
      object_type_plural = each.value.type
      in_schema          = local.schema_fqn[each.value.schema]
    }
  }

  depends_on = [snowflake_database_role.this, snowflake_grant_ownership.schema]
}

resource "snowflake_grant_privileges_to_account_role" "warehouse" {
  for_each = local.warehouse_grants

  account_role_name = snowflake_account_role.this[each.value.role].name
  privileges        = each.value.privileges

  on_account_object {
    object_type = "WAREHOUSE"
    object_name = format("\"%s\"", local.warehouse_names[each.value.warehouse])
  }

  depends_on = [snowflake_grant_ownership.warehouse]
}

# EXECUTE TASK is an account-level privilege that the task owner role needs to run any
# task. Only the ingestion role owns tasks (they run on the INGEST warehouse so that the
# resource monitor caps them), so only it receives the privilege. EXECUTE MANAGED TASK is
# not granted because serverless tasks would escape the resource monitor.
resource "snowflake_grant_privileges_to_account_role" "ingest_execute_task" {
  account_role_name = snowflake_account_role.this["INGEST"].name
  privileges        = ["EXECUTE TASK"]
  on_account        = true
}

resource "snowflake_grant_privileges_to_account_role" "security_admin_database" {
  count = var.security_admin_role_name == null ? 0 : 1

  account_role_name = var.security_admin_role_name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "DATABASE"
    object_name = local.database_fqn
  }

  depends_on = [snowflake_grant_ownership.database]
}

resource "snowflake_grant_privileges_to_account_role" "security_admin_schema" {
  count = var.security_admin_role_name == null ? 0 : 1

  account_role_name = var.security_admin_role_name
  privileges        = local.security_schema_privileges

  on_schema {
    schema_name = local.schema_fqn["SECURITY"]
  }

  depends_on = [snowflake_grant_ownership.schema]
}

# The security admin tests policies against real data, so it needs a warehouse and read
# access to the schemas where policies are attached; it never gets write access there.
resource "snowflake_grant_privileges_to_account_role" "security_admin_warehouse" {
  count = var.security_admin_role_name == null ? 0 : 1

  account_role_name = var.security_admin_role_name
  privileges        = ["USAGE"]

  on_account_object {
    object_type = "WAREHOUSE"
    object_name = snowflake_warehouse.this["ANALYTICS"].fully_qualified_name
  }

  depends_on = [snowflake_grant_ownership.warehouse]
}

resource "snowflake_grant_privileges_to_account_role" "security_admin_policy_schemas" {
  for_each = var.security_admin_role_name == null ? toset([]) : toset(local.marts_schemas)

  account_role_name = var.security_admin_role_name
  privileges        = ["USAGE"]

  on_schema {
    schema_name = local.schema_fqn[each.key]
  }

  depends_on = [snowflake_grant_ownership.schema]
}

# Engineers read ACCOUNT_USAGE cost and usage views (metering, storage, pipe and task usage
# history) through the SNOWFLAKE.USAGE_VIEWER database role instead of IMPORTED PRIVILEGES on
# the whole database. It does not cover object metadata views such as PIPES (OBJECT_VIEWER) or
# QUERY_HISTORY (GOVERNANCE_VIEWER): https://docs.snowflake.com/en/sql-reference/snowflake-db-roles
resource "snowflake_grant_database_role" "engineer_usage_viewer" {
  count = var.grant_usage_viewer_to_engineer ? 1 : 0

  database_role_name = "\"SNOWFLAKE\".\"USAGE_VIEWER\""
  parent_role_name   = snowflake_account_role.this["ENGINEER"].name
}
