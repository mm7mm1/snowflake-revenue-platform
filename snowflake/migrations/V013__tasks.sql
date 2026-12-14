-- Task graphs (spec 3.7). Owned by SRP_<ENV>_INGEST: Terraform grants EXECUTE TASK only to
-- that role, and all tasks of a graph must share one owner. Tasks call owner's rights
-- procedures, so the SQL inside them runs with SRP_<ENV>_OWNER privileges regardless.
-- All tasks run on SRP_<ENV>_INGEST_WH (not serverless) so the resource monitor caps them.
-- Created SUSPENDED (CREATE OR REPLACE always suspends); resume with
-- snowflake/operations/resume_tasks.sql once the deployment is validated.
USE ROLE SRP_<% env %>_INGEST;
USE DATABASE SRP_<% env %>;

-- Roots must be suspended before any task of their graph is replaced.
ALTER TASK IF EXISTS OPS.T_INGEST_BILLING_ROOT SUSPEND;
ALTER TASK IF EXISTS OPS.T_CDC_USAGE SUSPEND;
ALTER TASK IF EXISTS OPS.T_INGEST_REFERENCE_DAILY SUSPEND;

-- Hourly billing graph: load -> CDC, plus a finalizer that records the graph outcome.
-- Two automatic retries cover transient errors; three consecutive failed runs suspend the
-- graph so a persistent fault does not burn credits every hour (runbook: task-suspended).
CREATE OR REPLACE TASK OPS.T_INGEST_BILLING_ROOT
    WAREHOUSE = SRP_<% env %>_INGEST_WH
    SCHEDULE = 'USING CRON 5 * * * * UTC'
    OVERLAP_POLICY = NO_OVERLAP
    TIMEZONE = 'UTC'
    QUERY_TAG = 'srp:<% env %>:task:billing'
    USER_TASK_TIMEOUT_MS = 1800000
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
    COMMENT = 'Hourly COPY of billing events into RAW.BILLING_EVENTS.'
    TASK_AUTO_RETRY_ATTEMPTS = 2
AS
    CALL OPS.SP_LOAD_SOURCE('billing');

CREATE OR REPLACE TASK OPS.T_CDC_BILLING
    WAREHOUSE = SRP_<% env %>_INGEST_WH
    TIMEZONE = 'UTC'
    QUERY_TAG = 'srp:<% env %>:task:billing'
    USER_TASK_TIMEOUT_MS = 1800000
    COMMENT = 'Billing CDC: stream -> CLEAN/QUARANTINE in one transaction.'
    AFTER OPS.T_INGEST_BILLING_ROOT
AS
    CALL OPS.SP_CDC_BILLING_EVENTS();

CREATE OR REPLACE TASK OPS.T_FINALIZE_BILLING
    WAREHOUSE = SRP_<% env %>_INGEST_WH
    TIMEZONE = 'UTC'
    QUERY_TAG = 'srp:<% env %>:task:billing'
    USER_TASK_TIMEOUT_MS = 300000
    COMMENT = 'Records the billing graph outcome in OPS.TASK_GRAPH_RUNS.'
    FINALIZE = OPS.T_INGEST_BILLING_ROOT
AS
    CALL OPS.SP_RECORD_TASK_GRAPH_RUN(
        'billing',
        SYSTEM$TASK_RUNTIME_INFO('CURRENT_ROOT_TASK_UUID'),
        SYSTEM$TASK_RUNTIME_INFO('CURRENT_TASK_GRAPH_ORIGINAL_SCHEDULED_TIMESTAMP'),
        SYSTEM$TASK_RUNTIME_INFO('CURRENT_ROOT_TASK_NAME')
    );

-- Usage CDC: triggered by new stream data (no schedule). The minimum trigger interval
-- batches Snowpipe micro-loads: every trigger resumes the warehouse for at least 60 s, so an
-- unbounded trigger rate would keep an XS warehouse running around the clock.
CREATE OR REPLACE TASK OPS.T_CDC_USAGE
    WAREHOUSE = SRP_<% env %>_INGEST_WH
    OVERLAP_POLICY = NO_OVERLAP
    TIMEZONE = 'UTC'
    QUERY_TAG = 'srp:<% env %>:task:usage'
    USER_TASK_TIMEOUT_MS = 1800000
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
    COMMENT = 'Usage CDC, triggered when OPS.STRM_RAW_PRODUCT_USAGE_EVENTS has data.'
    TASK_AUTO_RETRY_ATTEMPTS = 2
    USER_TASK_MINIMUM_TRIGGER_INTERVAL_IN_SECONDS = 900
    WHEN SYSTEM$STREAM_HAS_DATA('OPS.STRM_RAW_PRODUCT_USAGE_EVENTS')  -- noqa: LT02
AS
    CALL OPS.SP_CDC_PRODUCT_USAGE_EVENTS();

-- Daily reference data (CRM, FX). One task: both loads are attempted even if one fails.
CREATE OR REPLACE TASK OPS.T_INGEST_REFERENCE_DAILY
    WAREHOUSE = SRP_<% env %>_INGEST_WH
    SCHEDULE = 'USING CRON 30 6 * * * UTC'
    OVERLAP_POLICY = NO_OVERLAP
    TIMEZONE = 'UTC'
    QUERY_TAG = 'srp:<% env %>:task:reference'
    USER_TASK_TIMEOUT_MS = 1800000
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
    COMMENT = 'Daily COPY of CRM accounts and FX rates.'
    TASK_AUTO_RETRY_ATTEMPTS = 2
AS
    CALL OPS.SP_LOAD_REFERENCE_DAILY();
