# Account roles are owned by the provisioner (the role that creates them), which keeps
# role membership a platform decision rather than an environment-owner decision.
resource "snowflake_account_role" "this" {
  for_each = local.account_roles

  name    = local.account_role_names[each.key]
  comment = each.value
}

resource "snowflake_grant_account_role" "owner_to_external" {
  for_each = local.external_role_parents

  role_name        = snowflake_account_role.this["OWNER"].name
  parent_role_name = each.value
}

resource "snowflake_grant_account_role" "hierarchy" {
  for_each = local.internal_role_hierarchy

  role_name        = snowflake_account_role.this[each.value.role].name
  parent_role_name = snowflake_account_role.this[each.value.parent].name
}

resource "snowflake_database_role" "this" {
  for_each = local.database_roles

  database = snowflake_database.this.name
  name     = each.key
  comment  = each.value

  depends_on = [snowflake_grant_ownership.database]
}

resource "snowflake_grant_database_role" "to_account_role" {
  for_each = local.database_role_grant_pairs

  database_role_name = local.database_role_fqn[each.value.database_role]
  parent_role_name   = snowflake_account_role.this[each.value.account_role].name

  depends_on = [snowflake_database_role.this]
}

resource "snowflake_grant_account_role" "to_user" {
  for_each = local.user_role_grants

  role_name = snowflake_account_role.this[each.value.role].name
  user_name = each.value.user
}
