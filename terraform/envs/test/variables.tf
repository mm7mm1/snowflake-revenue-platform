variable "gcp_project_id" {
  description = "GCP project for the landing bucket and Pub/Sub (no default on purpose)."
  type        = string
}

variable "gcp_region" {
  description = "GCP region; should match the Snowflake account region."
  type        = string
}

variable "snowflake_organization_name" {
  description = "Snowflake organization name."
  type        = string
}

variable "snowflake_account_name" {
  description = "Snowflake account name within the organization."
  type        = string
}

variable "snowflake_provisioner_user" {
  description = "Terraform service user created by terraform/bootstrap/bootstrap.sql."
  type        = string
  default     = "SRP_TERRAFORM_SVC"
}

variable "manage_resource_monitor" {
  description = "Manage SRP_<ENV>_RM through the account_admin provider."
  type        = bool
  default     = true
}

variable "snowflake_account_admin_user" {
  description = "Human administrator used only by the account_admin provider."
  type        = string
  default     = null

  validation {
    condition     = !var.manage_resource_monitor || var.snowflake_account_admin_user != null
    error_message = "snowflake_account_admin_user is required while manage_resource_monitor is true."
  }
}

variable "snowflake_account_admin_authenticator" {
  description = "Interactive authenticator for the administrator."
  type        = string
  default     = "EXTERNALBROWSER"

  validation {
    condition     = contains(["EXTERNALBROWSER", "USERNAME_PASSWORD_MFA"], var.snowflake_account_admin_authenticator)
    error_message = "Use EXTERNALBROWSER (SSO) or USERNAME_PASSWORD_MFA; ACCOUNTADMIN must not use a stored key."
  }
}

variable "monthly_credit_quota" {
  description = "Monthly credit quota of the environment resource monitor."
  type        = number
  default     = 10
}

variable "resource_monitor_notify_users" {
  description = "Users with verified email notified by the resource monitor."
  type        = list(string)
  default     = []
}

variable "data_retention_time_in_days" {
  description = "Time Travel retention of the environment database."
  type        = number
  default     = 1
}

variable "warehouse_sizes" {
  description = "Warehouse sizes by key."
  type        = map(string)
  default = {
    INGEST    = "XSMALL"
    TRANSFORM = "XSMALL"
    ANALYTICS = "XSMALL"
  }
}

variable "engineer_can_operate_ingestion" {
  description = "Grant the ingest role to engineers (test keeps engineers read-only)."
  type        = bool
  default     = false
}

variable "enterprise_features_enabled" {
  description = "Account is Enterprise edition or higher."
  type        = bool
  default     = false
}

variable "security_admin_role_name" {
  description = "Optional SRP_SECURITY_ADMIN role created by the bootstrap."
  type        = string
  default     = null
}

variable "transform_svc_rsa_public_key" {
  description = "Public key body of the dbt service user."
  type        = string
  default     = null
}

variable "transform_svc_rsa_public_key_2" {
  description = "Second public key used during rotation."
  type        = string
  default     = null
}

variable "service_user_network_policy" {
  description = "Existing network policy for the service users."
  type        = string
  default     = null
}

variable "ci_oidc_subject" {
  description = "GitHub Actions OIDC subject; non-null creates the CI service user."
  type        = string
  default     = null
}

variable "ci_granted_roles" {
  description = "Functional roles of the CI service user (first = default role)."
  type        = list(string)
  default     = ["TRANSFORMER"]
}

variable "ci_oidc_audiences" {
  description = "Optional OIDC audiences for the CI user."
  type        = list(string)
  default     = []
}

variable "engineer_users" {
  description = "Existing users granted the engineer role."
  type        = list(string)
  default     = []
}

variable "analyst_users" {
  description = "Existing users granted the analyst role."
  type        = list(string)
  default     = []
}

variable "notification_service_account" {
  description = "GCP_PUBSUB_SERVICE_ACCOUNT of SRP_<ENV>_GCS_NOTIFY_INT (second apply)."
  type        = string
  default     = null
}

variable "gcs_loader_role_version" {
  description = "Bump to recreate the environment within 44 days of a destroy (custom IAM role ID reuse)."
  type        = number
  default     = 1
}

variable "landing_bucket_force_destroy" {
  description = "Allow destroying a non-empty landing bucket."
  type        = bool
  default     = false
}
