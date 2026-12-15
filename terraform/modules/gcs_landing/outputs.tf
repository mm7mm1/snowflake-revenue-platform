output "bucket_name" {
  description = "Landing bucket name."
  value       = google_storage_bucket.landing.name
}

output "landing_url" {
  description = "URL for CREATE STAGE RAW.LANDING_STAGE (gcs://<bucket>/landing/)."
  value       = local.landing_url
}

output "storage_integration_name" {
  description = "Storage integration for RAW.LANDING_STAGE."
  value       = snowflake_storage_integration_gcs.landing.name
}

output "storage_integration_service_account" {
  description = "GCP service account Snowflake uses for the storage integration."
  value       = snowflake_storage_integration_gcs.landing.describe_output[0].service_account
}

output "pubsub_topic_id" {
  description = "Topic receiving OBJECT_FINALIZE events for landing/product/usage/."
  value       = google_pubsub_topic.usage.id
}

output "pubsub_subscription_name" {
  description = "Full subscription path for GCP_PUBSUB_SUBSCRIPTION_NAME in CREATE NOTIFICATION INTEGRATION."
  value       = google_pubsub_subscription.usage_snowpipe.id
}

output "usage_notification_prefix" {
  description = "Object prefix that triggers Snowpipe notifications."
  value       = local.usage_prefix
}
