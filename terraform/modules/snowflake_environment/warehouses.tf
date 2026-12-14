resource "snowflake_warehouse" "this" {
  for_each = local.warehouses

  name                         = local.warehouse_names[each.key]
  comment                      = each.value.comment
  warehouse_type               = "STANDARD"
  warehouse_size               = var.warehouse_sizes[each.key]
  auto_suspend                 = local.warehouse_auto_suspend
  auto_resume                  = "true"
  initially_suspended          = true
  statement_timeout_in_seconds = each.value.statement_timeout_in_seconds
  # Cluster counts are left unset: single cluster is the default and multi-cluster
  # warehouses need Enterprise edition.

  lifecycle {
    # The monitor is assigned by snowflake_execute.assign_resource_monitor under
    # ACCOUNTADMIN; without this the provisioner would try to unset it on every plan.
    # Consequence: Terraform does not detect a monitor that was unset or changed outside
    # Terraform, and snowflake_execute does not re-run on drift. Drift is caught after every
    # deployment by snowflake/tests/infrastructure_validation.sql (warehouse_resource_monitor
    # fails); repair with terraform apply -replace='<assign_resource_monitor address>'.
    ignore_changes = [resource_monitor]
  }
}

resource "snowflake_grant_ownership" "warehouse" {
  for_each = local.warehouses

  account_role_name   = snowflake_account_role.this["OWNER"].name
  outbound_privileges = "COPY"

  on {
    object_type = "WAREHOUSE"
    object_name = format("\"%s\"", local.warehouse_names[each.key])
  }

  depends_on = [
    snowflake_warehouse.this,
    snowflake_grant_account_role.owner_to_external,
  ]
}

# Only ACCOUNTADMIN can create resource monitors and assign warehouses to them, so these
# resources use the separately authenticated account_admin provider. Resource monitors
# cap warehouse credits only; Snowpipe and other serverless features are covered by
# budgets instead (spec 3.4).
resource "snowflake_resource_monitor" "this" {
  count    = var.manage_resource_monitor ? 1 : 0
  provider = snowflake.account_admin

  name                      = local.resource_monitor_name
  credit_quota              = var.monthly_credit_quota
  notify_triggers           = local.resource_monitor_notify
  suspend_trigger           = 100
  suspend_immediate_trigger = 110
  notify_users              = length(var.resource_monitor_notify_users) > 0 ? var.resource_monitor_notify_users : null
  # frequency/start_timestamp are left unset (the provider requires both or neither). The
  # default schedule resets used credits at the beginning of each calendar month, 00:00 UTC:
  # https://docs.snowflake.com/en/user-guide/resource-monitors
}

# MONITOR lets SRP_<ENV>_OWNER see the monitor (SHOW RESOURCE MONITORS), so the post-deploy
# infrastructure validation can confirm quota and triggers and fail when it cannot. Only
# ACCOUNTADMIN can grant privileges on a resource monitor; MONITOR does not allow changes.
resource "snowflake_grant_privileges_to_account_role" "resource_monitor_to_owner" {
  count    = var.manage_resource_monitor ? 1 : 0
  provider = snowflake.account_admin

  account_role_name = snowflake_account_role.this["OWNER"].name
  privileges        = ["MONITOR"]

  on_account_object {
    object_type = "RESOURCE MONITOR"
    object_name = snowflake_resource_monitor.this[0].name
  }
}

resource "snowflake_execute" "assign_resource_monitor" {
  for_each = var.manage_resource_monitor ? local.warehouses : {}
  provider = snowflake.account_admin

  execute = format("ALTER WAREHOUSE \"%s\" SET RESOURCE_MONITOR = \"%s\"", snowflake_warehouse.this[each.key].name, snowflake_resource_monitor.this[0].name)
  revert  = format("ALTER WAREHOUSE IF EXISTS \"%s\" UNSET RESOURCE_MONITOR", snowflake_warehouse.this[each.key].name)

  depends_on = [snowflake_grant_ownership.warehouse]
}
