variable "environment" {
  description = "Environment code; becomes the SRP_<ENV> prefix of every object."
  type        = string

  validation {
    condition     = contains(["dev", "test", "prod"], var.environment)
    error_message = "environment must be one of dev, test, prod."
  }
}

variable "provisioner_role_name" {
  description = "Account role Terraform runs as (created by terraform/bootstrap/bootstrap.sql)."
  type        = string
  default     = "SRP_PROVISIONER"
}

variable "data_retention_time_in_days" {
  description = "Time Travel retention for the database. Standard edition allows 0 or 1."
  type        = number
  default     = 1

  validation {
    condition     = var.data_retention_time_in_days >= 0 && var.data_retention_time_in_days <= 90
    error_message = "data_retention_time_in_days must be between 0 and 90."
  }
}

variable "warehouse_sizes" {
  description = "Size per warehouse key (INGEST, TRANSFORM, ANALYTICS)."
  type        = map(string)
  default = {
    INGEST    = "XSMALL"
    TRANSFORM = "XSMALL"
    ANALYTICS = "XSMALL"
  }

  validation {
    condition     = toset(keys(var.warehouse_sizes)) == toset(["INGEST", "TRANSFORM", "ANALYTICS"])
    error_message = "warehouse_sizes must have exactly the keys INGEST, TRANSFORM, ANALYTICS."
  }
}

variable "manage_resource_monitor" {
  description = "Create the resource monitor and assign it to the warehouses through the snowflake.account_admin provider. Set false only if an administrator manages the monitor outside Terraform."
  type        = bool
  default     = true
}

variable "monthly_credit_quota" {
  description = "Monthly credit quota of SRP_<ENV>_RM (spec 3.4: dev 20, test 10)."
  type        = number

  validation {
    condition     = var.monthly_credit_quota > 0
    error_message = "monthly_credit_quota must be positive."
  }
}

variable "resource_monitor_notify_users" {
  description = "Users (with verified email) notified by the warehouse resource monitor; at most five non-admin users."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.resource_monitor_notify_users) <= 5
    error_message = "A warehouse resource monitor accepts at most five non-admin notification users."
  }
}

variable "engineer_can_operate_ingestion" {
  description = "Grant SRP_<ENV>_INGEST to SRP_<ENV>_ENGINEER so engineers can run and fix pipelines (dev only)."
  type        = bool
  default     = false
}

variable "enterprise_features_enabled" {
  description = "Account is Enterprise edition or higher: creates SRP_<ENV>_PII_READER and policy privileges on the SECURITY schema."
  type        = bool
  default     = false
}

variable "security_admin_role_name" {
  description = "Optional platform role (SRP_SECURITY_ADMIN, created by the bootstrap) that manages objects in the SECURITY schema."
  type        = string
  default     = null
}

variable "transform_svc_rsa_public_key" {
  description = "Public key (single line, no PEM header) of SRP_<ENV>_TRANSFORM_SVC. Null leaves the user without a usable credential."
  type        = string
  default     = null

  validation {
    condition     = var.transform_svc_rsa_public_key == null || !strcontains(coalesce(var.transform_svc_rsa_public_key, "x"), "-----")
    error_message = "Pass the key body only, without the BEGIN/END PUBLIC KEY lines."
  }
}

variable "transform_svc_rsa_public_key_2" {
  description = "Second public key slot, used only during key rotation."
  type        = string
  default     = null

  validation {
    condition     = var.transform_svc_rsa_public_key_2 == null || !strcontains(coalesce(var.transform_svc_rsa_public_key_2, "x"), "-----")
    error_message = "Pass the key body only, without the BEGIN/END PUBLIC KEY lines."
  }
}

variable "service_user_network_policy" {
  description = "Existing network policy attached to the service users. Recommended; required by Snowflake for programmatic access tokens on service users."
  type        = string
  default     = null
}

variable "ci_oidc_subject" {
  description = "GitHub Actions OIDC subject repo:<owner>/<repo>:environment:<env>. Non-null creates SRP_<ENV>_CI_SVC with workload identity federation."
  type        = string
  default     = null

  # Only environment subjects: a branch or pull_request subject would let any workflow run on
  # that ref assume the CI user, bypassing the environment's required reviewers.
  validation {
    condition     = var.ci_oidc_subject == null || can(regex("^repo:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+:environment:[^:*]+$", var.ci_oidc_subject))
    error_message = "ci_oidc_subject must be repo:<owner>/<repo>:environment:<environment> (no branch, pull_request or wildcard subjects)."
  }
}

variable "ci_oidc_audiences" {
  description = "Optional OIDC audience list for the CI user; must match the audience the workflow requests."
  type        = list(string)
  default     = []
}

variable "ci_granted_roles" {
  description = "Functional roles granted to the CI service user; the first one is its default role. The snowflake/ migrations run as OWNER, so a deploying CI user needs it; keep that to approval-gated environments."
  type        = list(string)
  default     = ["TRANSFORMER"]

  validation {
    condition     = length(var.ci_granted_roles) > 0 && alltrue([for r in var.ci_granted_roles : contains(["TRANSFORMER", "INGEST", "ENGINEER", "ANALYST", "OWNER"], r)])
    error_message = "ci_granted_roles must be a non-empty subset of TRANSFORMER, INGEST, ENGINEER, ANALYST, OWNER."
  }
}

variable "engineer_users" {
  description = "Existing (SSO/SCIM-managed) users granted SRP_<ENV>_ENGINEER."
  type        = list(string)
  default     = []
}

variable "analyst_users" {
  description = "Existing users granted SRP_<ENV>_ANALYST."
  type        = list(string)
  default     = []
}

variable "pii_reader_users" {
  description = "Existing users granted SRP_<ENV>_PII_READER (requires enterprise_features_enabled)."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.pii_reader_users) == 0 || var.enterprise_features_enabled
    error_message = "pii_reader_users requires enterprise_features_enabled = true."
  }
}

variable "grant_usage_viewer_to_engineer" {
  description = "Grant SNOWFLAKE.USAGE_VIEWER to the engineer role for cost and history monitoring queries."
  type        = bool
  default     = true
}
