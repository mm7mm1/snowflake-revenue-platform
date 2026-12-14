-- Resource monitor coverage: every SRP_<ENV>_ warehouse must be assigned to SRP_<ENV>_RM.
-- Run: snow sql -f snowflake/monitoring/resource_monitor_coverage.sql -D env=DEV
-- Warehouses outside the monitor (for example benchmark warehouses left behind) are uncapped.
-- The monitor is owned by ACCOUNTADMIN (only it can create monitors); Terraform grants MONITOR
-- on it to SRP_<ENV>_OWNER, so this role also sees quota and usage in SHOW RESOURCE MONITORS.
-- Serverless features are never covered (serverless_costs.sql).
-- https://docs.snowflake.com/en/user-guide/resource-monitors
USE ROLE SRP_<% env %>_OWNER;

SHOW WAREHOUSES LIKE 'SRP\\_<% env %>\\_%';

SELECT
    "name" AS warehouse_name,
    "size",
    "state",
    "resource_monitor",
    COALESCE(UPPER("resource_monitor") = 'SRP_<% env %>_RM', FALSE) AS covered
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()))
ORDER BY covered, warehouse_name;

-- With SRP_PROVISIONER / ACCOUNTADMIN only:
--   SHOW RESOURCE MONITORS LIKE 'SRP\\_DEV\\_RM';
--   SELECT "name", "credit_quota", "used_credits", "remaining_credits", "notify_at", "suspend_at",
--          "suspend_immediately_at", "end_time"
--   FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
