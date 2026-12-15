# Offline tests: both provider configurations are mocked, so nothing connects to
# Snowflake. Assertions run against the plan, i.e. against configuration-derived values.

mock_provider "snowflake" {}

mock_provider "snowflake" {
  alias = "account_admin"
}

variables {
  environment                  = "test"
  monthly_credit_quota         = 10
  transform_svc_rsa_public_key = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAexampleplaceholderonly"
}

run "warehouses_suspend_quickly_and_resume_automatically" {
  command = plan

  assert {
    condition     = length(snowflake_warehouse.this) == 3
    error_message = "Expected exactly the INGEST, TRANSFORM and ANALYTICS warehouses."
  }

  assert {
    condition     = alltrue([for w in snowflake_warehouse.this : w.auto_suspend > 0 && w.auto_suspend <= 60])
    error_message = "Every warehouse must auto-suspend after at most 60 seconds (0 would mean never)."
  }

  assert {
    condition     = alltrue([for w in snowflake_warehouse.this : w.auto_resume == "true" && w.initially_suspended])
    error_message = "Every warehouse must auto-resume and be created suspended."
  }

  assert {
    condition = (
      snowflake_warehouse.this["INGEST"].statement_timeout_in_seconds == 1800 &&
      snowflake_warehouse.this["TRANSFORM"].statement_timeout_in_seconds == 1800 &&
      snowflake_warehouse.this["ANALYTICS"].statement_timeout_in_seconds == 600
    )
    error_message = "Statement timeouts must follow spec 3.4."
  }

  assert {
    condition     = alltrue([for w in snowflake_warehouse.this : w.warehouse_size == "XSMALL" && startswith(w.name, "SRP_TEST_")])
    error_message = "Warehouses must be XSMALL and carry the SRP_TEST_ prefix."
  }
}

run "every_warehouse_is_assigned_to_the_resource_monitor" {
  command = plan

  assert {
    condition = (
      snowflake_resource_monitor.this[0].name == "SRP_TEST_RM" &&
      snowflake_resource_monitor.this[0].credit_quota == 10 &&
      snowflake_resource_monitor.this[0].notify_triggers == toset([75, 90]) &&
      snowflake_resource_monitor.this[0].suspend_trigger == 100 &&
      snowflake_resource_monitor.this[0].suspend_immediate_trigger == 110
    )
    error_message = "Resource monitor must match spec 3.4 (quota, notify 75/90, suspend 100, suspend immediately 110)."
  }

  assert {
    condition     = toset(keys(snowflake_execute.assign_resource_monitor)) == toset(keys(snowflake_warehouse.this))
    error_message = "Every warehouse needs a resource monitor assignment."
  }

  assert {
    condition = alltrue([
      for k, w in snowflake_warehouse.this :
      snowflake_execute.assign_resource_monitor[k].execute == format("ALTER WAREHOUSE \"%s\" SET RESOURCE_MONITOR = \"SRP_TEST_RM\"", w.name)
    ])
    error_message = "Each assignment must point its own warehouse at SRP_TEST_RM."
  }
}

run "owner_role_can_see_the_resource_monitor" {
  command = plan

  assert {
    condition = (
      snowflake_grant_privileges_to_account_role.resource_monitor_to_owner[0].account_role_name == "SRP_TEST_OWNER" &&
      snowflake_grant_privileges_to_account_role.resource_monitor_to_owner[0].privileges == toset(["MONITOR"]) &&
      snowflake_grant_privileges_to_account_role.resource_monitor_to_owner[0].on_account_object[0].object_type == "RESOURCE MONITOR" &&
      snowflake_grant_privileges_to_account_role.resource_monitor_to_owner[0].on_account_object[0].object_name == "SRP_TEST_RM"
    )
    error_message = "SRP_TEST_OWNER needs MONITOR (only) on SRP_TEST_RM so the infrastructure validation can confirm it."
  }
}

run "resource_monitor_can_be_left_to_an_administrator" {
  command = plan

  variables {
    manage_resource_monitor = false
  }

  assert {
    condition     = length(snowflake_resource_monitor.this) == 0 && length(snowflake_execute.assign_resource_monitor) == 0 && length(snowflake_grant_privileges_to_account_role.resource_monitor_to_owner) == 0
    error_message = "No ACCOUNTADMIN resources may be planned when manage_resource_monitor is false."
  }
}

run "all_schemas_use_managed_access" {
  command = plan

  assert {
    condition     = length(snowflake_schema.this) == 10
    error_message = "Expected the ten schemas of spec 3."
  }

  assert {
    condition     = alltrue([for s in snowflake_schema.this : s.with_managed_access == "true" && s.database == "SRP_TEST"])
    error_message = "Every schema must be a managed access schema in SRP_TEST."
  }

  assert {
    condition     = snowflake_database.this.data_retention_time_in_days == 1 && snowflake_database.this.drop_public_schema_on_creation
    error_message = "Database must use 1-day retention by default and drop PUBLIC."
  }
}

run "environment_objects_are_owned_by_the_owner_role" {
  command = plan

  assert {
    condition = alltrue(concat(
      [snowflake_grant_ownership.database.account_role_name == "SRP_TEST_OWNER"],
      [for g in snowflake_grant_ownership.schema : g.account_role_name == "SRP_TEST_OWNER"],
      [for g in snowflake_grant_ownership.warehouse : g.account_role_name == "SRP_TEST_OWNER"],
    ))
    error_message = "Database, schemas and warehouses must be owned by SRP_TEST_OWNER."
  }

  assert {
    condition     = length(snowflake_grant_ownership.schema) == 10 && length(snowflake_grant_ownership.warehouse) == 3
    error_message = "Every schema and warehouse needs an ownership transfer."
  }

  assert {
    condition     = toset([for g in snowflake_grant_account_role.owner_to_external : g.parent_role_name]) == toset(["SYSADMIN", "SRP_PROVISIONER"])
    error_message = "SRP_TEST_OWNER must roll up to SYSADMIN and to the provisioner."
  }
}

run "analyst_has_no_raw_access" {
  command = plan

  assert {
    condition     = [for g in snowflake_grant_database_role.to_account_role : g.database_role_name if g.parent_role_name == "SRP_TEST_ANALYST"] == ["\"SRP_TEST\".\"MARTS_R\""]
    error_message = "The analyst role must receive exactly one database role, MARTS_R."
  }

  assert {
    condition     = length([for g in snowflake_grant_account_role.hierarchy : g if g.parent_role_name == "SRP_TEST_ANALYST"]) == 0
    error_message = "No account role may be granted to the analyst role."
  }

  assert {
    condition = alltrue([
      for g in snowflake_grant_privileges_to_database_role.schema :
      !contains(["\"SRP_TEST\".\"RAW\"", "\"SRP_TEST\".\"CLEAN\"", "\"SRP_TEST\".\"QUARANTINE\"", "\"SRP_TEST\".\"OPS\"", "\"SRP_TEST\".\"STAGING\"", "\"SRP_TEST\".\"INTERMEDIATE\""], g.on_schema[0].schema_name)
      if g.database_role_name == "\"SRP_TEST\".\"MARTS_R\""
    ])
    error_message = "MARTS_R may only use CORE and MARTS."
  }

  assert {
    condition = alltrue([
      for g in snowflake_grant_privileges_to_database_role.future_objects :
      contains(["\"SRP_TEST\".\"CORE\"", "\"SRP_TEST\".\"MARTS\""], g.on_schema_object[0].future[0].in_schema) && g.privileges == toset(["SELECT"])
      if g.database_role_name == "\"SRP_TEST\".\"MARTS_R\""
    ])
    error_message = "MARTS_R future grants must be SELECT-only and limited to CORE and MARTS."
  }

  assert {
    condition     = length([for g in snowflake_grant_privileges_to_account_role.warehouse : g if g.account_role_name == "SRP_TEST_ANALYST" && g.on_account_object[0].object_name != "\"SRP_TEST_ANALYTICS_WH\""]) == 0
    error_message = "The analyst role may only use the analytics warehouse."
  }
}

run "every_read_schema_has_future_grants" {
  command = plan

  assert {
    condition = alltrue([
      for s in ["RAW", "CLEAN", "QUARANTINE", "OPS", "STAGING", "INTERMEDIATE", "CORE", "MARTS"] :
      anytrue([for g in snowflake_grant_privileges_to_database_role.future_objects : g.on_schema_object[0].future[0].in_schema == "\"SRP_TEST\".\"${s}\"" && g.on_schema_object[0].future[0].object_type_plural == "TABLES"])
    ])
    error_message = "Every schema read by a functional role needs a future TABLES grant."
  }

  assert {
    condition     = keys(snowflake_grant_privileges_to_database_role.future_objects) == keys(snowflake_grant_privileges_to_database_role.existing_objects)
    error_message = "Each future grant needs a matching ON ALL grant for existing objects."
  }
}

run "ingest_role_cannot_write_the_ingestion_layer" {
  command = plan

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.existing_objects :
      length(setintersection(g.privileges, toset(["INSERT", "UPDATE", "DELETE", "TRUNCATE"]))) == 0
      if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\""
    ])
    error_message = "RAW_RW must not hold DML or TRUNCATE: the owner's rights procedures write as SRP_TEST_OWNER."
  }

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.future_objects :
      length(setintersection(g.privileges, toset(["INSERT", "UPDATE", "DELETE", "TRUNCATE"]))) == 0
      if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\""
    ])
    error_message = "RAW_RW future grants must not include DML or TRUNCATE."
  }

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.schema :
      g.privileges == (endswith(g.on_schema[0].schema_name, "\"OPS\"") ? toset(["USAGE", "CREATE TASK"]) : toset(["USAGE"]))
      if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\""
    ])
    error_message = "RAW_RW schema privileges: USAGE everywhere, CREATE TASK only in OPS."
  }

  assert {
    # Guards the filters above against matching nothing.
    condition = (
      length([for g in snowflake_grant_privileges_to_database_role.schema : g if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\""]) == 4 &&
      length([for g in snowflake_grant_privileges_to_database_role.existing_objects : g if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\""]) == 11
    )
    error_message = "Expected 4 RAW_RW schema grants and 11 RAW_RW object grants (tables and views in 4 schemas, streams, tasks, pipes)."
  }

  assert {
    condition     = length([for k, g in snowflake_grant_privileges_to_database_role.future_objects : k if g.database_role_name == "\"SRP_TEST\".\"RAW_RW\"" && contains(["STAGES", "FILE FORMATS"], g.on_schema_object[0].future[0].object_type_plural)]) == 0
    error_message = "RAW_RW needs no stage or file format access; the procedures read the stage as OWNER."
  }
}

# USAGE on an owner's rights procedure lets the caller act as OWNER, so procedures are granted
# one by one in snowflake/migrations, never by schema (external review, finding 2).
run "no_role_gets_procedures_by_schema" {
  command = plan

  variables {
    # The widest inheritance: engineers hold INGEST as well.
    engineer_can_operate_ingestion = true
  }

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.future_objects :
      !contains(["PROCEDURES", "FUNCTIONS"], g.on_schema_object[0].future[0].object_type_plural)
    ])
    error_message = "A future grant on procedures would give operator procedures (retraction, replay) to a runtime role."
  }

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.existing_objects :
      !contains(["PROCEDURES", "FUNCTIONS"], g.on_schema_object[0].all[0].object_type_plural)
    ])
    error_message = "An ON ALL grant on procedures would give operator procedures (retraction, replay) to a runtime role."
  }

  assert {
    condition = alltrue([
      for k, g in snowflake_grant_privileges_to_database_role.schema :
      !contains(g.privileges, "CREATE PROCEDURE") && !contains(g.privileges, "OWNERSHIP") && g.all_privileges != true
    ])
    error_message = "Only SRP_<ENV>_OWNER creates procedures."
  }

  assert {
    # Guards the filters above against matching nothing.
    condition     = length(snowflake_grant_privileges_to_database_role.future_objects) > 0 && length(snowflake_grant_privileges_to_database_role.existing_objects) > 0
    error_message = "No object grants were planned, so the assertions above prove nothing."
  }
}

run "ingest_role_runs_tasks_without_serverless" {
  command = plan

  assert {
    condition = (
      snowflake_grant_privileges_to_account_role.ingest_execute_task.account_role_name == "SRP_TEST_INGEST" &&
      snowflake_grant_privileges_to_account_role.ingest_execute_task.privileges == toset(["EXECUTE TASK"]) &&
      snowflake_grant_privileges_to_account_role.ingest_execute_task.on_account
    )
    error_message = "Only EXECUTE TASK (not EXECUTE MANAGED TASK) is granted, to the ingest role."
  }
}

run "service_user_is_type_service_with_key_pair" {
  command = plan

  assert {
    condition = (
      snowflake_service_user.transform.name == "SRP_TEST_TRANSFORM_SVC" &&
      snowflake_service_user.transform.default_role == "SRP_TEST_TRANSFORMER" &&
      snowflake_service_user.transform.default_warehouse == "SRP_TEST_TRANSFORM_WH" &&
      snowflake_service_user.transform.default_secondary_roles_option == "NONE"
    )
    error_message = "Service user defaults must follow spec 3.5."
  }

  assert {
    condition     = snowflake_service_user.transform.rsa_public_key == var.transform_svc_rsa_public_key
    error_message = "The service user must authenticate with the supplied public key."
  }

  assert {
    # The resource type itself is the guarantee: snowflake_service_user creates
    # TYPE = SERVICE users and its schema has no password attribute. Checking the planned
    # object's attribute names keeps that true if the resource type is ever changed.
    condition     = contains(keys(snowflake_service_user.transform), "rsa_public_key") && !contains(keys(snowflake_service_user.transform), "password")
    error_message = "The service user must be a key-pair user without a password attribute."
  }

  assert {
    condition     = length(snowflake_service_user.ci) == 0
    error_message = "No CI user is created unless an OIDC subject is configured."
  }
}

run "ci_user_uses_github_oidc" {
  command = plan

  variables {
    ci_oidc_subject = "repo:example-org/snowflake-revenue-platform:environment:test"
  }

  assert {
    condition = (
      snowflake_service_user.ci[0].name == "SRP_TEST_CI_SVC" &&
      snowflake_service_user.ci[0].default_workload_identity[0].oidc[0].issuer == "https://token.actions.githubusercontent.com" &&
      snowflake_service_user.ci[0].default_workload_identity[0].oidc[0].subject == "repo:example-org/snowflake-revenue-platform:environment:test" &&
      snowflake_service_user.ci[0].rsa_public_key == null
    )
    error_message = "The CI user must use GitHub OIDC workload identity and no key pair."
  }

  assert {
    condition     = keys(snowflake_grant_account_role.ci_svc) == ["TRANSFORMER"]
    error_message = "The CI user gets only the transformer role by default."
  }
}

run "dev_engineers_can_operate_ingestion" {
  command = plan

  variables {
    environment                    = "dev"
    monthly_credit_quota           = 20
    engineer_can_operate_ingestion = true
  }

  assert {
    condition     = contains(keys(snowflake_grant_account_role.hierarchy), "INGEST|ENGINEER")
    error_message = "In dev the ingest role is granted to the engineer role."
  }

  assert {
    condition     = snowflake_resource_monitor.this[0].credit_quota == 20 && snowflake_database.this.name == "SRP_DEV"
    error_message = "Dev uses its own quota and database."
  }
}

run "pii_reader_exists_only_on_enterprise" {
  command = plan

  assert {
    condition     = !contains(keys(snowflake_account_role.this), "PII_READER")
    error_message = "PII_READER is not created on Standard edition."
  }
}

run "rejects_unknown_environment" {
  command = plan

  variables {
    environment = "staging"
  }

  expect_failures = [var.environment]
}

run "rejects_branch_oidc_subject" {
  command = plan

  variables {
    ci_oidc_subject = "repo:example-org/snowflake-revenue-platform:ref:refs/heads/main"
  }

  expect_failures = [var.ci_oidc_subject]
}

run "rejects_pem_formatted_public_key" {
  command = plan

  variables {
    transform_svc_rsa_public_key = "-----BEGIN PUBLIC KEY-----MIIB-----END PUBLIC KEY-----"
  }

  expect_failures = [var.transform_svc_rsa_public_key]
}
