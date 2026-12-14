# Wiring test for the test root with mocked providers (no backend, no credentials).

mock_provider "snowflake" {}

mock_provider "snowflake" {
  alias = "account_admin"
}

mock_provider "google" {}

variables {
  gcp_project_id               = "example-project-id"
  gcp_region                   = "europe-west4"
  snowflake_organization_name  = "EXAMPLEORG"
  snowflake_account_name       = "EXAMPLEACCOUNT"
  snowflake_account_admin_user = "EXAMPLE_ADMIN"
}

run "test_root_wires_modules_with_test_settings" {
  command = plan

  assert {
    condition = (
      output.database_name == "SRP_TEST" &&
      output.resource_monitor_name == "SRP_TEST_RM" &&
      output.storage_integration_name == "SRP_TEST_GCS_INT" &&
      output.landing_url == "gcs://example-project-id-srp-test-landing/landing/" &&
      output.notification_integration_name == "SRP_TEST_GCS_NOTIFY_INT"
    )
    error_message = "Test root must expose the spec 3.4-3.6 names."
  }

  assert {
    condition     = module.gcs_landing.storage_integration_name == "SRP_TEST_GCS_INT"
    error_message = "Storage integration name mismatch."
  }
}

run "admin_user_is_required_for_the_resource_monitor" {
  command = plan

  variables {
    snowflake_account_admin_user = null
  }

  expect_failures = [var.snowflake_account_admin_user]
}
