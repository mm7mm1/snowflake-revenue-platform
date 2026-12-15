variable "environment" {
  description = "Environment code (dev, test, prod)."
  type        = string

  validation {
    condition     = contains(["dev", "test", "prod"], var.environment)
    error_message = "environment must be one of dev, test, prod."
  }
}

variable "project_id" {
  description = "GCP project that holds the landing bucket and Pub/Sub resources."
  type        = string
}

variable "location" {
  description = "Bucket location; keep it in the Snowflake account's region to avoid egress."
  type        = string
}

variable "stage_owner_role_name" {
  description = "Snowflake account role that creates RAW.LANDING_STAGE (SRP_<ENV>_OWNER, snowflake/migrations) and therefore needs USAGE on the storage integration."
  type        = string
}

variable "object_retention_days" {
  description = "Age after which landed files are deleted (spec 3.6: 90)."
  type        = number
  default     = 90
}

variable "noncurrent_version_retention_days" {
  description = "Days a replaced or deleted object version is kept before it is removed; bounds versioning cost."
  type        = number
  default     = 7
}

variable "force_destroy" {
  description = "Allow terraform destroy to delete a non-empty bucket. Keep false outside disposable environments."
  type        = bool
  default     = false
}

variable "notification_service_account" {
  description = "GCP_PUBSUB_SERVICE_ACCOUNT from DESC NOTIFICATION INTEGRATION SRP_<ENV>_GCS_NOTIFY_INT. Null until the SQL has created the integration."
  type        = string
  default     = null
}

variable "loader_role_version" {
  description = "Suffix of the custom IAM role ID. GCP reserves a deleted role ID for up to 44 days, so bump this to recreate an environment sooner after a destroy."
  type        = number
  default     = 1
}

variable "labels" {
  description = "Labels applied to GCP resources."
  type        = map(string)
  default     = {}
}
