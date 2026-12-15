terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    snowflake = {
      source  = "snowflakedb/snowflake"
      version = "~> 2.25"
    }
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
  }

  # Partial configuration: terraform init -backend-config=backend.hcl
  # (see backend.hcl.example). One state prefix per environment.
  backend "gcs" {}
}
