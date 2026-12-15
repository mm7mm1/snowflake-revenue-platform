-- Deployment audit. scripts/deploy_snowflake_sql.sh appends one row per applied file, which
-- gives the failed-deployment runbook a pre-deploy timestamp for Time Travel restores.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE TABLE IF NOT EXISTS OPS.SCHEMA_MIGRATIONS (
    DEPLOY_ID VARCHAR NOT NULL,
    SCRIPT_NAME VARCHAR NOT NULL,
    SCRIPT_SHA256 VARCHAR NOT NULL,
    APPLIED_AT TIMESTAMP_TZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
    APPLIED_BY VARCHAR NOT NULL DEFAULT CURRENT_USER(),
    APPLIED_ROLE VARCHAR NOT NULL DEFAULT CURRENT_ROLE()
)
COMMENT = 'One row per migration file applied by scripts/deploy_snowflake_sql.sh.';
