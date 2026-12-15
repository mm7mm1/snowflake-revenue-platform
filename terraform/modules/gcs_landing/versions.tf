terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 8.12.0, < 9.0.0"
    }
    snowflake = {
      source  = "snowflakedb/snowflake"
      version = ">= 2.25.0, < 3.0.0"
    }
  }
}
