-- Append-only streams, one per consumer (the CDC procedure). Never CREATE OR REPLACE here:
-- that would reset the offset. Recreation is an operation (snowflake/operations/
-- stream_recovery.sql), not a migration.
-- SELECT is granted to RAW_RW because the task owner (SRP_<ENV>_INGEST) evaluates
-- SYSTEM$STREAM_HAS_DATA in the triggered task's WHEN clause.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- noqa: disable=LT02
CREATE STREAM IF NOT EXISTS OPS.STRM_RAW_BILLING_EVENTS
    ON TABLE RAW.BILLING_EVENTS
    APPEND_ONLY = TRUE
    COMMENT = 'CDC input for OPS.SP_CDC_BILLING_EVENTS. Single consumer.';

CREATE STREAM IF NOT EXISTS OPS.STRM_RAW_PRODUCT_USAGE_EVENTS
    ON TABLE RAW.PRODUCT_USAGE_EVENTS
    APPEND_ONLY = TRUE
    COMMENT = 'CDC input for OPS.SP_CDC_PRODUCT_USAGE_EVENTS. Single consumer.';

-- noqa: enable=LT02
GRANT SELECT ON STREAM OPS.STRM_RAW_BILLING_EVENTS TO DATABASE ROLE SRP_<% env %>.RAW_RW;
GRANT SELECT ON STREAM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS TO DATABASE ROLE SRP_<% env %>.RAW_RW;
