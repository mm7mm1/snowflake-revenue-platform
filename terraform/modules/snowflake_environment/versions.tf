terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    snowflake = {
      source  = "snowflakedb/snowflake"
      version = ">= 2.25.0, < 3.0.0"
      # Resource monitors can only be created and assigned by ACCOUNTADMIN, so the
      # caller passes a second, separately authenticated configuration for them.
      configuration_aliases = [snowflake.account_admin]
    }
  }
}
