# Offline tests with mocked providers; nothing connects to Google Cloud or Snowflake.

mock_provider "google" {
  mock_data "google_storage_project_service_account" {
    defaults = {
      email_address = "service-000000000000@gs-project-accounts.iam.gserviceaccount.com"
    }
  }
}

mock_provider "snowflake" {}

variables {
  environment           = "test"
  project_id            = "example-project"
  location              = "EUROPE-WEST4"
  stage_owner_role_name = "SRP_TEST_OWNER"
}

run "bucket_is_private_versioned_and_expiring" {
  command = plan

  assert {
    condition     = google_storage_bucket.landing.name == "example-project-srp-test-landing"
    error_message = "Bucket name must follow <project>-srp-<env>-landing."
  }

  assert {
    condition = (
      google_storage_bucket.landing.uniform_bucket_level_access &&
      google_storage_bucket.landing.public_access_prevention == "enforced" &&
      google_storage_bucket.landing.versioning[0].enabled
    )
    error_message = "Bucket needs uniform access, enforced public access prevention and versioning."
  }

  assert {
    condition     = anytrue([for r in google_storage_bucket.landing.lifecycle_rule : one(r.action).type == "Delete" && one(r.condition).age == 90])
    error_message = "Objects must be deleted after 90 days."
  }

  assert {
    condition     = !google_storage_bucket.landing.force_destroy
    error_message = "force_destroy must default to false."
  }
}

run "integration_is_limited_to_the_landing_prefix" {
  command = plan

  assert {
    condition = (
      snowflake_storage_integration_gcs.landing.name == "SRP_TEST_GCS_INT" &&
      snowflake_storage_integration_gcs.landing.storage_allowed_locations == toset(["gcs://example-project-srp-test-landing/landing/"])
    )
    error_message = "Storage integration must be restricted to gcs://<bucket>/landing/."
  }

  assert {
    condition     = toset(google_project_iam_custom_role.snowflake_loader.permissions) == toset(["storage.buckets.get", "storage.objects.get", "storage.objects.list"])
    error_message = "The loader role must be read-only."
  }

  assert {
    condition     = snowflake_grant_privileges_to_account_role.integration_usage.account_role_name == "SRP_TEST_OWNER" && snowflake_grant_privileges_to_account_role.integration_usage.privileges == toset(["USAGE"])
    error_message = "Only the stage owner role gets USAGE on the integration."
  }
}

run "usage_notifications_feed_a_dedicated_pull_subscription" {
  command = plan

  assert {
    condition = (
      google_storage_notification.usage.object_name_prefix == "landing/product/usage/" &&
      google_storage_notification.usage.event_types == toset(["OBJECT_FINALIZE"]) &&
      google_storage_notification.usage.payload_format == "JSON_API_V1"
    )
    error_message = "Only finalized usage files may trigger notifications."
  }

  assert {
    condition     = google_pubsub_subscription.usage_snowpipe.expiration_policy[0].ttl == "" && length(google_pubsub_subscription.usage_snowpipe.push_config) == 0
    error_message = "Subscription must be pull-based and never expire."
  }

  assert {
    condition     = length(google_pubsub_subscription_iam_member.snowflake_subscriber) == 0 && length(google_project_iam_member.snowflake_monitoring_viewer) == 0
    error_message = "Notification IAM waits for the integration's service account."
  }
}

run "notification_service_account_gets_subscriber_and_monitoring_viewer" {
  command = plan

  variables {
    notification_service_account = "example-sa@example-project.iam.gserviceaccount.com"
  }

  assert {
    condition = (
      google_pubsub_subscription_iam_member.snowflake_subscriber[0].role == "roles/pubsub.subscriber" &&
      google_pubsub_subscription_iam_member.snowflake_subscriber[0].member == "serviceAccount:example-sa@example-project.iam.gserviceaccount.com" &&
      google_project_iam_member.snowflake_monitoring_viewer[0].role == "roles/monitoring.viewer"
    )
    error_message = "Snowflake's notification service account needs subscriber and monitoring viewer."
  }
}
