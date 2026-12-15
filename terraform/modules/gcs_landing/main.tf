locals {
  env                      = upper(var.environment)
  bucket_name              = "${var.project_id}-srp-${var.environment}-landing"
  landing_url              = "gcs://${local.bucket_name}/landing/"
  usage_prefix             = "landing/product/usage/"
  storage_integration_name = "SRP_${local.env}_GCS_INT"
  labels                   = merge(var.labels, { system = "srp", environment = var.environment })
}

resource "google_storage_bucket" "landing" {
  project                     = var.project_id
  name                        = local.bucket_name
  location                    = var.location
  storage_class               = "STANDARD"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = var.force_destroy
  labels                      = local.labels

  # Versioning protects against accidental overwrites of delivered files; the rules
  # below keep it from growing without bound.
  versioning {
    enabled = true
  }

  lifecycle_rule {
    condition {
      age        = var.object_retention_days
      with_state = "LIVE"
    }
    action {
      type = "Delete"
    }
  }

  lifecycle_rule {
    condition {
      days_since_noncurrent_time = var.noncurrent_version_retention_days
      with_state                 = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }
}

# Snowflake documents exactly these permissions for loading only (no PURGE, no unload).
# roles/storage.objectViewer alone lacks storage.buckets.get, and adding
# roles/storage.legacyBucketReader would also work but grants more than needed, so a
# custom role bound on the bucket is the least-privilege option.
resource "google_project_iam_custom_role" "snowflake_loader" {
  project     = var.project_id
  role_id     = "srp_${var.environment}_snowflake_gcs_loader_v${var.loader_role_version}"
  title       = "SRP ${var.environment} Snowflake GCS loader"
  description = "Read-only access for the Snowflake storage integration SRP_${local.env}_GCS_INT."
  permissions = [
    "storage.buckets.get",
    "storage.objects.get",
    "storage.objects.list",
  ]
}

resource "google_storage_bucket_iam_member" "snowflake_loader" {
  bucket = google_storage_bucket.landing.name
  role   = google_project_iam_custom_role.snowflake_loader.name
  member = "serviceAccount:${snowflake_storage_integration_gcs.landing.describe_output[0].service_account}"
}
