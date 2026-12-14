-- Change tracking on the base tables of the dbt dynamic table MARTS.MART_DUNNING_QUEUE.
-- Incremental refresh of a dynamic table needs change tracking on every base table. Snowflake
-- enables it automatically only when the dynamic table's owner owns the base table; these tables
-- are owned by SRP_<ENV>_OWNER and the dynamic table by SRP_<ENV>_TRANSFORMER, so it is enabled
-- here. Cost: hidden change-tracking columns add a small amount of storage per changed row
-- (docs/cost-management.md). ALTER ... SET is idempotent, so this file is safe to re-run.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

ALTER TABLE CLEAN.BILLING_EVENTS SET CHANGE_TRACKING = TRUE;
ALTER TABLE RAW.FX_RATES SET CHANGE_TRACKING = TRUE;
