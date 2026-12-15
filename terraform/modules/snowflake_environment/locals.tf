locals {
  env    = upper(var.environment)
  prefix = "SRP_${local.env}"

  database_name = local.prefix
  database_fqn  = format("\"%s\"", local.database_name)

  # Spec 3: schema -> purpose. Every schema is created WITH MANAGED ACCESS.
  schemas = {
    RAW          = "Lossless landing tables, stages, file formats, pipes."
    CLEAN        = "Deduplicated, validated event tables written by CDC."
    QUARANTINE   = "Rejected records with error codes."
    OPS          = "Audit, batch tracking, file registry, procedures, tasks, streams."
    STAGING      = "dbt staging views."
    INTERMEDIATE = "dbt intermediate models."
    CORE         = "Dimensions and facts."
    MARTS        = "Analytics marts."
    MONITORING   = "dbt data quality models (volume, drift, duplicates, reconciliation)."
    SECURITY     = "Policies and mapping tables."
  }
  schema_fqn = { for s in keys(local.schemas) : s => format("\"%s\".\"%s\"", local.database_name, s) }

  ingest_schemas    = ["RAW", "CLEAN", "QUARANTINE", "OPS"]
  analytics_schemas = ["STAGING", "INTERMEDIATE", "CORE", "MARTS", "MONITORING"]
  marts_schemas     = ["CORE", "MARTS"]

  # Spec 3.4. Timeouts bound runaway statements; auto-suspend stays at the 60 s billing minimum.
  warehouses = {
    INGEST    = { statement_timeout_in_seconds = 1800, comment = "COPY and CDC tasks." }
    TRANSFORM = { statement_timeout_in_seconds = 1800, comment = "dbt." }
    ANALYTICS = { statement_timeout_in_seconds = 600, comment = "Analysts and Streamlit." }
  }
  warehouse_names         = { for k in keys(local.warehouses) : k => "${local.prefix}_${k}_WH" }
  warehouse_auto_suspend  = 60
  resource_monitor_name   = "${local.prefix}_RM"
  resource_monitor_notify = [75, 90]

  # Spec 3.5 functional (account) roles.
  base_account_roles = {
    OWNER       = "Owns the environment database, schemas, warehouses and snowflake/ objects; inherits all workload roles."
    INGEST      = "Runs COPY, Snowpipe, streams and CDC; owns the ingestion tasks."
    TRANSFORMER = "dbt service role."
    ENGINEER    = "Human developer: read all layers."
    ANALYST     = "Read-only access to CORE and MARTS."
  }
  account_roles = merge(
    local.base_account_roles,
    var.enterprise_features_enabled ? { PII_READER = "Sees unmasked PII through masking policies (Enterprise edition)." } : {},
  )
  account_role_names = { for k in keys(local.account_roles) : k => "${local.prefix}_${k}" }

  # Spec 3.5 access roles (database roles inside the environment database).
  database_roles = {
    RAW_RW       = "Ingestion runtime: read RAW, CLEAN, QUARANTINE, OPS; own and run tasks; call the load and CDC procedures granted one by one in the migrations. No direct writes."
    RAW_R        = "Read on RAW, CLEAN, QUARANTINE, OPS."
    ANALYTICS_RW = "Build dbt models in STAGING, INTERMEDIATE, CORE, MARTS, MONITORING."
    ANALYTICS_R  = "Read STAGING, INTERMEDIATE, CORE, MARTS, MONITORING."
    MARTS_R      = "Read CORE and MARTS."
  }
  database_role_fqn = { for r in keys(local.database_roles) : r => format("\"%s\".\"%s\"", local.database_name, r) }

  # Database role -> account role mapping (spec 3.5).
  database_role_grants = {
    INGEST      = ["RAW_RW"]
    TRANSFORMER = ["RAW_R", "ANALYTICS_RW"]
    ENGINEER    = ["RAW_R", "ANALYTICS_R"]
    ANALYST     = ["MARTS_R"]
  }
  database_role_grant_pairs = merge([
    for account_role, db_roles in local.database_role_grants : {
      for db_role in db_roles : "${db_role}|${account_role}" => { database_role = db_role, account_role = account_role }
    }
  ]...)

  # Account role hierarchy. Every functional role rolls up to OWNER, OWNER to SYSADMIN.
  # OWNER is also granted to the provisioner so Terraform can still alter and drop the
  # objects after their ownership moves to OWNER. PII_READER deliberately stays outside
  # the hierarchy so that SYSADMIN sessions do not see unmasked PII.
  internal_role_hierarchy = merge(
    {
      "INGEST|OWNER"      = { role = "INGEST", parent = "OWNER" }
      "TRANSFORMER|OWNER" = { role = "TRANSFORMER", parent = "OWNER" }
      "ENGINEER|OWNER"    = { role = "ENGINEER", parent = "OWNER" }
      "ANALYST|ENGINEER"  = { role = "ANALYST", parent = "ENGINEER" }
    },
    var.engineer_can_operate_ingestion ? { "INGEST|ENGINEER" = { role = "INGEST", parent = "ENGINEER" } } : {},
  )
  external_role_parents = {
    SYSADMIN    = "SYSADMIN"
    PROVISIONER = var.provisioner_role_name
  }

  # Schema-level privileges per database role.
  schema_privileges = {
    # V013 creates the task graphs as SRP_<ENV>_INGEST, so CREATE TASK in OPS is the only
    # CREATE privilege; every other object is created by SRP_<ENV>_OWNER migrations.
    RAW_RW       = { for s in local.ingest_schemas : s => s == "OPS" ? ["USAGE", "CREATE TASK"] : ["USAGE"] }
    RAW_R        = { for s in local.ingest_schemas : s => ["USAGE"] }
    ANALYTICS_RW = { for s in local.analytics_schemas : s => ["USAGE", "CREATE TABLE", "CREATE VIEW", "CREATE DYNAMIC TABLE"] }
    ANALYTICS_R  = { for s in local.analytics_schemas : s => ["USAGE"] }
    MARTS_R      = { for s in local.marts_schemas : s => ["USAGE"] }
  }
  schema_grants = merge([
    for db_role, by_schema in local.schema_privileges : {
      for schema, privileges in by_schema : "${db_role}|${schema}" => { database_role = db_role, schema = schema, privileges = privileges }
    }
  ]...)

  # Object privileges, granted ON ALL (objects that already exist) and ON FUTURE (objects
  # created later) per schema. Schema-level future grants are used instead of
  # database-level ones because they take precedence and keep each grant scoped.
  dml = ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE"]
  object_grant_specs = [
    # The tasks call owner's rights procedures (V008-V011), which read the stage and write
    # RAW, CLEAN, QUARANTINE and OPS as SRP_<ENV>_OWNER. The ingestion role itself therefore
    # gets no INSERT/UPDATE/DELETE/TRUNCATE and no stage or file format access, so a leaked
    # INGEST session cannot rewrite or empty the ingestion layer.
    #
    # PROCEDURES must never be listed here. USAGE on an owner's rights procedure is the right
    # to act as SRP_<ENV>_OWNER, and an ALL/FUTURE grant would hand every new procedure,
    # including operator ones such as SP_RETRACT_EVENT, to the ingestion role. Each migration
    # grants USAGE on the procedure it creates (ADR 0005).
    { role = "RAW_RW", schemas = local.ingest_schemas, type = "TABLES", privileges = ["SELECT"] },
    { role = "RAW_RW", schemas = local.ingest_schemas, type = "VIEWS", privileges = ["SELECT"] },
    # Kept on the assumption that the task owner needs it to evaluate SYSTEM$STREAM_HAS_DATA in
    # the triggered usage task (the required privilege is not documented). SELECT cannot
    # advance a stream offset; that needs DML, which this role does not have.
    { role = "RAW_RW", schemas = ["OPS"], type = "STREAMS", privileges = ["SELECT"] },
    { role = "RAW_RW", schemas = ["OPS"], type = "TASKS", privileges = ["MONITOR", "OPERATE"] },
    { role = "RAW_RW", schemas = ["RAW"], type = "PIPES", privileges = ["MONITOR", "OPERATE"] },

    { role = "RAW_R", schemas = local.ingest_schemas, type = "TABLES", privileges = ["SELECT"] },
    { role = "RAW_R", schemas = local.ingest_schemas, type = "VIEWS", privileges = ["SELECT"] },
    # Read-only pipeline observability (SHOW/DESCRIBE, task and pipe history).
    { role = "RAW_R", schemas = local.ingest_schemas, type = "TASKS", privileges = ["MONITOR"] },
    { role = "RAW_R", schemas = local.ingest_schemas, type = "PIPES", privileges = ["MONITOR"] },

    { role = "ANALYTICS_RW", schemas = local.analytics_schemas, type = "TABLES", privileges = local.dml },
    { role = "ANALYTICS_RW", schemas = local.analytics_schemas, type = "VIEWS", privileges = ["SELECT"] },
    { role = "ANALYTICS_RW", schemas = local.analytics_schemas, type = "DYNAMIC TABLES", privileges = ["SELECT", "MONITOR", "OPERATE"] },

    { role = "ANALYTICS_R", schemas = local.analytics_schemas, type = "TABLES", privileges = ["SELECT"] },
    { role = "ANALYTICS_R", schemas = local.analytics_schemas, type = "VIEWS", privileges = ["SELECT"] },
    { role = "ANALYTICS_R", schemas = local.analytics_schemas, type = "DYNAMIC TABLES", privileges = ["SELECT"] },

    { role = "MARTS_R", schemas = local.marts_schemas, type = "TABLES", privileges = ["SELECT"] },
    { role = "MARTS_R", schemas = local.marts_schemas, type = "VIEWS", privileges = ["SELECT"] },
    { role = "MARTS_R", schemas = local.marts_schemas, type = "DYNAMIC TABLES", privileges = ["SELECT"] },
  ]
  object_grants = merge([
    for spec in local.object_grant_specs : {
      for schema in spec.schemas : "${spec.role}|${schema}|${spec.type}" => {
        database_role = spec.role
        schema        = schema
        type          = spec.type
        privileges    = spec.privileges
      }
    }
  ]...)

  # Warehouses are account objects, so their privileges go to account roles.
  warehouse_grants = {
    "INGEST|INGEST"         = { role = "INGEST", warehouse = "INGEST", privileges = ["USAGE"] }
    "TRANSFORMER|TRANSFORM" = { role = "TRANSFORMER", warehouse = "TRANSFORM", privileges = ["USAGE"] }
    "ENGINEER|ANALYTICS"    = { role = "ENGINEER", warehouse = "ANALYTICS", privileges = ["USAGE", "MONITOR"] }
    "ENGINEER|INGEST"       = { role = "ENGINEER", warehouse = "INGEST", privileges = ["MONITOR"] }
    "ENGINEER|TRANSFORM"    = { role = "ENGINEER", warehouse = "TRANSFORM", privileges = ["MONITOR"] }
    "ANALYST|ANALYTICS"     = { role = "ANALYST", warehouse = "ANALYTICS", privileges = ["USAGE"] }
  }

  security_schema_privileges = concat(
    ["USAGE", "CREATE TABLE"],
    var.enterprise_features_enabled ? ["CREATE MASKING POLICY", "CREATE ROW ACCESS POLICY"] : [],
  )

  user_role_grants = merge(
    { for u in var.engineer_users : "ENGINEER|${u}" => { role = "ENGINEER", user = u } },
    { for u in var.analyst_users : "ANALYST|${u}" => { role = "ANALYST", user = u } },
    { for u in var.pii_reader_users : "PII_READER|${u}" => { role = "PII_READER", user = u } },
  )

  transform_svc_name = "${local.prefix}_TRANSFORM_SVC"
  ci_svc_name        = "${local.prefix}_CI_SVC"
  github_oidc_issuer = "https://token.actions.githubusercontent.com"
}
