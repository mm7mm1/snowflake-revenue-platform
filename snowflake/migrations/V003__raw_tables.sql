-- RAW landing tables (spec 3.1). Created IF NOT EXISTS: RAW is the system of record and a
-- migration must never replace it. CHANGE_TRACKING is enabled up front so that streams can
-- be created by any role with CREATE STREAM, not only by the table owner.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE TABLE IF NOT EXISTS RAW.BILLING_EVENTS (
    RAW_LINE VARCHAR NOT NULL COMMENT 'Original NDJSON line, byte for byte.',
    _SOURCE_FILE VARCHAR NOT NULL COMMENT 'METADATA$FILENAME, relative to RAW.LANDING_STAGE.',
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) NOT NULL COMMENT 'METADATA$FILE_ROW_NUMBER.',
    _SOURCE_FILE_CONTENT_KEY VARCHAR COMMENT 'METADATA$FILE_CONTENT_KEY.',
    _SOURCE_FILE_LAST_MODIFIED TIMESTAMP_TZ COMMENT 'METADATA$FILE_LAST_MODIFIED, stored as UTC.',
    _LOAD_BATCH_ID VARCHAR NOT NULL COMMENT 'OPS.INGESTION_BATCHES.BATCH_ID, PIPE:<content key> or replay-<uuid>.',
    _INGESTED_AT TIMESTAMP_TZ NOT NULL COMMENT 'METADATA$START_SCAN_TIME of the load.',
    _REPLAY_OF_QUARANTINE_ID VARCHAR COMMENT 'QUARANTINE_ID this corrected line replaces; NULL for delivered lines.'
)
CHANGE_TRACKING = TRUE
COMMENT = 'Billing provider events, one row per delivered line (duplicates included).';

CREATE TABLE IF NOT EXISTS RAW.PRODUCT_USAGE_EVENTS (
    RAW_LINE VARCHAR NOT NULL COMMENT 'Original NDJSON line, byte for byte.',
    _SOURCE_FILE VARCHAR NOT NULL COMMENT 'METADATA$FILENAME, relative to RAW.LANDING_STAGE.',
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) NOT NULL COMMENT 'METADATA$FILE_ROW_NUMBER.',
    _SOURCE_FILE_CONTENT_KEY VARCHAR COMMENT 'METADATA$FILE_CONTENT_KEY.',
    _SOURCE_FILE_LAST_MODIFIED TIMESTAMP_TZ COMMENT 'METADATA$FILE_LAST_MODIFIED, stored as UTC.',
    _LOAD_BATCH_ID VARCHAR NOT NULL COMMENT 'OPS.INGESTION_BATCHES.BATCH_ID, PIPE:<content key> or replay-<uuid>.',
    _INGESTED_AT TIMESTAMP_TZ NOT NULL COMMENT 'METADATA$START_SCAN_TIME of the load.',
    _REPLAY_OF_QUARANTINE_ID VARCHAR COMMENT 'QUARANTINE_ID this corrected line replaces; NULL for delivered lines.'
)
CHANGE_TRACKING = TRUE
COMMENT = 'Product usage events, one row per delivered line (duplicates included).';

-- CRM columns are header-driven. New header columns are added by OPS.SP_LOAD_SOURCE (managed
-- schema evolution: INFER_SCHEMA, ALTER TABLE ADD COLUMN, OPS.SCHEMA_EVOLUTION_LOG) because
-- table-level ENABLE_SCHEMA_EVOLUTION does not apply to COPY run by a task. MATCH_BY_COLUMN_NAME
-- forbids a COPY transformation, so file metadata comes from INCLUDE_METADATA and
-- _LOAD_BATCH_ID is stamped by the load procedure in the same transaction as the COPY.
CREATE TABLE IF NOT EXISTS RAW.CRM_ACCOUNTS (
    ACCOUNT_ID VARCHAR,
    ACCOUNT_NAME VARCHAR,
    BILLING_CUSTOMER_ID VARCHAR,
    SEGMENT VARCHAR,
    INDUSTRY VARCHAR,
    COUNTRY_CODE VARCHAR,
    REGION VARCHAR,
    OWNER_EMAIL VARCHAR,
    EMPLOYEE_BAND VARCHAR,
    IS_DELETED VARCHAR,
    MODIFIED_AT VARCHAR,
    _SOURCE_FILE VARCHAR COMMENT 'METADATA$FILENAME via INCLUDE_METADATA.',
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) COMMENT 'METADATA$FILE_ROW_NUMBER via INCLUDE_METADATA.',
    _INGESTED_AT TIMESTAMP_TZ COMMENT 'METADATA$START_SCAN_TIME via INCLUDE_METADATA.',
    _LOAD_BATCH_ID VARCHAR COMMENT 'Stamped by OPS.SP_LOAD_SOURCE after the COPY, same transaction.'
)
COMMENT = 'CRM account export rows as text; new CSV columns are added by OPS.SP_LOAD_SOURCE.';

CREATE TABLE IF NOT EXISTS RAW.FX_RATES (
    RATE_DATE VARCHAR,
    CURRENCY VARCHAR,
    RATE_TO_USD VARCHAR,
    PUBLISHED_AT VARCHAR,
    _SOURCE_FILE VARCHAR NOT NULL COMMENT 'METADATA$FILENAME.',
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) NOT NULL COMMENT 'METADATA$FILE_ROW_NUMBER.',
    _INGESTED_AT TIMESTAMP_TZ NOT NULL COMMENT 'METADATA$START_SCAN_TIME.',
    _LOAD_BATCH_ID VARCHAR NOT NULL COMMENT 'OPS.INGESTION_BATCHES.BATCH_ID.'
)
COMMENT = 'Daily FX rates as text, restatements included (latest published_at wins downstream).';

-- Existing deployments: CREATE TABLE IF NOT EXISTS does not change a table, so additive columns
-- are applied here. ADD COLUMN IF NOT EXISTS is a no-op on re-runs. Adding a column does not
-- recreate the table, so the streams on it are expected to keep their offsets (unverified).
ALTER TABLE RAW.BILLING_EVENTS ADD COLUMN IF NOT EXISTS _REPLAY_OF_QUARANTINE_ID VARCHAR
COMMENT 'QUARANTINE_ID this corrected line replaces; NULL for delivered lines.';
ALTER TABLE RAW.PRODUCT_USAGE_EVENTS ADD COLUMN IF NOT EXISTS _REPLAY_OF_QUARANTINE_ID VARCHAR
COMMENT 'QUARANTINE_ID this corrected line replaces; NULL for delivered lines.';

-- Deployments created before managed evolution had ENABLE_SCHEMA_EVOLUTION = TRUE. Turning it
-- off makes an interactive call behave exactly like the task: columns are only ever added by
-- the procedure, which logs every change.
ALTER TABLE RAW.CRM_ACCOUNTS SET ENABLE_SCHEMA_EVOLUTION = FALSE;
