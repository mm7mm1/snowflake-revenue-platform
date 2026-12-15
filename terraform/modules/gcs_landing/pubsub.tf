# Snowpipe auto-ingest for product usage files only (spec 3.6, 3.7): GCS publishes
# OBJECT_FINALIZE events for landing/product/usage/ to a topic that Snowflake pulls from.

data "google_storage_project_service_account" "gcs" {
  project = var.project_id
}

resource "google_pubsub_topic" "usage" {
  project = var.project_id
  name    = "srp-${var.environment}-usage-landing"
  labels  = local.labels
}

resource "google_pubsub_topic_iam_member" "gcs_publisher" {
  project = var.project_id
  topic   = google_pubsub_topic.usage.name
  role    = "roles/pubsub.publisher"
  member  = "serviceAccount:${data.google_storage_project_service_account.gcs.email_address}"
}

resource "google_storage_notification" "usage" {
  bucket             = google_storage_bucket.landing.name
  topic              = google_pubsub_topic.usage.id
  payload_format     = "JSON_API_V1"
  event_types        = ["OBJECT_FINALIZE"]
  object_name_prefix = local.usage_prefix

  depends_on = [google_pubsub_topic_iam_member.gcs_publisher]
}

# Pull subscription dedicated to Snowflake (push is not supported and the subscription
# must not be shared with other consumers).
resource "google_pubsub_subscription" "usage_snowpipe" {
  project = var.project_id
  name    = "srp-${var.environment}-usage-snowpipe"
  topic   = google_pubsub_topic.usage.id
  labels  = local.labels

  # Pub/Sub deletes subscriptions that are inactive for 31 days by default; a paused
  # environment must not silently lose its notification channel.
  expiration_policy {
    ttl = ""
  }
}

# Granted only after SQL has created SRP_<ENV>_GCS_NOTIFY_INT and reported its service
# account; CREATE PIPE ... AUTO_INGEST fails until the subscriber role is in place.
resource "google_pubsub_subscription_iam_member" "snowflake_subscriber" {
  count = var.notification_service_account == null ? 0 : 1

  project      = var.project_id
  subscription = google_pubsub_subscription.usage_snowpipe.name
  role         = "roles/pubsub.subscriber"
  member       = "serviceAccount:${var.notification_service_account}"
}

# Required by Snowflake to read subscription backlog metrics. Project-level because
# Cloud Monitoring has no per-subscription IAM.
resource "google_project_iam_member" "snowflake_monitoring_viewer" {
  count = var.notification_service_account == null ? 0 : 1

  project = var.project_id
  role    = "roles/monitoring.viewer"
  member  = "serviceAccount:${var.notification_service_account}"
}
