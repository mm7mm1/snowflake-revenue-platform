# snowflake_service_user always creates TYPE = SERVICE users: no password, no MFA, no
# Snowsight login. They authenticate with a key pair (dbt) or workload identity (CI).
resource "snowflake_service_user" "transform" {
  name                           = local.transform_svc_name
  comment                        = "dbt service user (key-pair authentication)."
  default_role                   = snowflake_account_role.this["TRANSFORMER"].name
  default_warehouse              = snowflake_warehouse.this["TRANSFORM"].name
  default_namespace              = local.database_name
  default_secondary_roles_option = "NONE"
  rsa_public_key                 = var.transform_svc_rsa_public_key
  rsa_public_key_2               = var.transform_svc_rsa_public_key_2
  network_policy                 = var.service_user_network_policy
}

resource "snowflake_grant_account_role" "transform_svc" {
  role_name = snowflake_account_role.this["TRANSFORMER"].name
  user_name = snowflake_service_user.transform.name
}

# GitHub Actions authenticates through workload identity federation: the workflow's
# short-lived OIDC token is exchanged directly, so no Snowflake secret is stored in CI.
resource "snowflake_service_user" "ci" {
  count = var.ci_oidc_subject == null ? 0 : 1

  name                           = local.ci_svc_name
  comment                        = "GitHub Actions CI user (workload identity federation, OIDC)."
  default_role                   = snowflake_account_role.this[var.ci_granted_roles[0]].name
  default_warehouse              = snowflake_warehouse.this["TRANSFORM"].name
  default_namespace              = local.database_name
  default_secondary_roles_option = "NONE"
  network_policy                 = var.service_user_network_policy

  default_workload_identity {
    oidc {
      issuer             = local.github_oidc_issuer
      subject            = var.ci_oidc_subject
      oidc_audience_list = length(var.ci_oidc_audiences) > 0 ? var.ci_oidc_audiences : null
    }
  }
}

resource "snowflake_grant_account_role" "ci_svc" {
  for_each = var.ci_oidc_subject == null ? toset([]) : toset(var.ci_granted_roles)

  role_name = snowflake_account_role.this[each.key].name
  user_name = snowflake_service_user.ci[0].name
}
