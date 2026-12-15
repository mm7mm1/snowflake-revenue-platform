-- Operational tables (spec 3.3) plus the internal objects the CDC procedures rely on.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE TABLE IF NOT EXISTS OPS.INGESTION_BATCHES (
    BATCH_ID VARCHAR NOT NULL,
    SOURCE VARCHAR NOT NULL COMMENT 'billing | usage | crm | fx',
    STARTED_AT TIMESTAMP_TZ NOT NULL,
    FINISHED_AT TIMESTAMP_TZ,
    STATUS VARCHAR NOT NULL COMMENT 'RUNNING | SUCCEEDED | FAILED | PARTIAL',
    FILES_SEEN NUMBER(38, 0),
    FILES_LOADED NUMBER(38, 0),
    FILES_SKIPPED NUMBER(38, 0),
    FILES_FAILED NUMBER(38, 0),
    ROWS_LOADED NUMBER(38, 0),
    ERROR_CLASS VARCHAR COMMENT 'SOURCE_MISSING | LOAD_FAILED | CDC_FAILED | ...',
    ERROR_MESSAGE VARCHAR,
    CONSTRAINT PK_INGESTION_BATCHES PRIMARY KEY (BATCH_ID) NOT ENFORCED
)
COMMENT = 'One row per load run. RUNNING rows older than the task timeout indicate a killed run.';

CREATE TABLE IF NOT EXISTS OPS.FILE_LOAD_AUDIT (
    BATCH_ID VARCHAR NOT NULL,
    SOURCE VARCHAR NOT NULL,
    FILE_NAME VARCHAR NOT NULL COMMENT 'Path relative to RAW.LANDING_STAGE.',
    FILE_CONTENT_KEY VARCHAR COMMENT 'METADATA$FILE_CONTENT_KEY; NULL when no row of the file was loaded.',
    STATUS VARCHAR NOT NULL COMMENT 'LOADED | SKIPPED_ALREADY_LOADED | LOAD_FAILED',
    ROWS_PARSED NUMBER(38, 0),
    ROWS_LOADED NUMBER(38, 0),
    FIRST_ERROR VARCHAR,
    LOGGED_AT TIMESTAMP_TZ NOT NULL
)
COMMENT = 'One row per file per batch. Skipped files are logged once per new object version.';

CREATE TABLE IF NOT EXISTS OPS.CDC_RUNS (
    CDC_BATCH_ID VARCHAR NOT NULL,
    SOURCE VARCHAR NOT NULL COMMENT 'billing_events | product_usage_events (the dbt models filter on these).',
    STARTED_AT TIMESTAMP_TZ NOT NULL,
    FINISHED_AT TIMESTAMP_TZ,
    ROWS_READ NUMBER(38, 0),
    ROWS_INSERTED NUMBER(38, 0),
    ROWS_DUPLICATE NUMBER(38, 0),
    ROWS_QUARANTINED NUMBER(38, 0),
    STATUS VARCHAR NOT NULL COMMENT 'SUCCEEDED (committed with the batch) | FAILED (written after rollback)',
    ERROR_MESSAGE VARCHAR,
    CONSTRAINT PK_CDC_RUNS PRIMARY KEY (CDC_BATCH_ID) NOT ENFORCED
)
COMMENT = 'CDC audit. Invariant: ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED.';

-- Column list follows the dbt on-run-end hook (dbt/macros/log_run_results.sql), which is
-- the only writer. RUN_STARTED_AT is NTZ because dbt sends a UTC wall-clock literal; a TZ
-- column would attach the session time zone to it.
CREATE TABLE IF NOT EXISTS OPS.DBT_RUN_RESULTS (
    INVOCATION_ID VARCHAR NOT NULL,
    RUN_STARTED_AT TIMESTAMP_NTZ NOT NULL COMMENT 'UTC.',
    COMMAND VARCHAR,
    TARGET_NAME VARCHAR,
    DBT_VERSION VARCHAR,
    NODE_UNIQUE_ID VARCHAR NOT NULL,
    NODE_NAME VARCHAR,
    RESOURCE_TYPE VARCHAR,
    STATUS VARCHAR,
    EXECUTION_TIME_S NUMBER(18, 3),
    ROWS_AFFECTED NUMBER(38, 0),
    FAILURES NUMBER(38, 0),
    MESSAGE VARCHAR
)
COMMENT = 'dbt node results, one row per executed node per invocation.';

-- The transformer writes through ANALYTICS_RW; USAGE on OPS is needed for the INSERT and
-- is not part of ANALYTICS_RW's layer grants.
GRANT USAGE ON SCHEMA OPS TO DATABASE ROLE SRP_<% env %>.ANALYTICS_RW;
GRANT INSERT, SELECT ON TABLE OPS.DBT_RUN_RESULTS TO DATABASE ROLE SRP_<% env %>.ANALYTICS_RW;

CREATE TABLE IF NOT EXISTS OPS.TASK_GRAPH_RUNS (
    ROOT_TASK_NAME VARCHAR,
    ROOT_TASK_ID VARCHAR,
    GRAPH_SCHEDULED_AT TIMESTAMP_TZ,
    SOURCE VARCHAR NOT NULL,
    TASKS_SUCCEEDED NUMBER(38, 0),
    TASKS_FAILED NUMBER(38, 0),
    TASKS_OTHER NUMBER(38, 0),
    LOAD_BATCH_ID VARCHAR,
    LOAD_STATUS VARCHAR,
    CDC_BATCH_ID VARCHAR,
    CDC_STATUS VARCHAR,
    STATUS VARCHAR NOT NULL COMMENT 'SUCCEEDED | PARTIAL | FAILED',
    NEEDS_ATTENTION BOOLEAN NOT NULL,
    FIRST_ERROR VARCHAR,
    RECORDED_AT TIMESTAMP_TZ NOT NULL DEFAULT CURRENT_TIMESTAMP()
)
COMMENT = 'Written by the finalizer task of each graph; the alerting signal for scheduled pipelines.';

-- CDC mutex: one single-row table per source. UPDATE, DELETE and MERGE on a standard table
-- block each other per table (row-level locking exists only for hybrid tables), so a shared
-- lock table would make usage CDC wait for a long billing transaction. The first statement of
-- every CDC (or retraction) transaction updates the row, which serialises writers of that
-- source until COMMIT and keeps _CDC_PROCESSED_AT monotonic even for manual calls.
-- https://docs.snowflake.com/en/sql-reference/transactions#resource-locking
CREATE TABLE IF NOT EXISTS OPS.CDC_LOCK_BILLING_EVENTS (
    LAST_LOCKED_AT TIMESTAMP_TZ,
    LAST_CDC_BATCH_ID VARCHAR
)
COMMENT = 'Single row; serialises CDC and retraction transactions for billing.';

CREATE TABLE IF NOT EXISTS OPS.CDC_LOCK_PRODUCT_USAGE_EVENTS (
    LAST_LOCKED_AT TIMESTAMP_TZ,
    LAST_CDC_BATCH_ID VARCHAR
)
COMMENT = 'Single row; serialises CDC and retraction transactions for usage.';

INSERT INTO OPS.CDC_LOCK_BILLING_EVENTS (LAST_LOCKED_AT, LAST_CDC_BATCH_ID)
SELECT
    NULL AS last_locked_at,
    NULL AS last_cdc_batch_id
WHERE NOT EXISTS (SELECT 1 FROM OPS.CDC_LOCK_BILLING_EVENTS);

INSERT INTO OPS.CDC_LOCK_PRODUCT_USAGE_EVENTS (LAST_LOCKED_AT, LAST_CDC_BATCH_ID)
SELECT
    NULL AS last_locked_at,
    NULL AS last_cdc_batch_id
WHERE NOT EXISTS (SELECT 1 FROM OPS.CDC_LOCK_PRODUCT_USAGE_EVENTS);

-- The earlier shared lock table held only mutex rows (no history), so dropping it loses nothing.
DROP TABLE IF EXISTS OPS.CDC_LOCKS;

-- Managed schema evolution audit (spec 2.5 "reported by drift check"): one row per column that
-- OPS.SP_LOAD_SOURCE added to a RAW table. Same columns as the local simulation's table, so the
-- dbt drift model reads both.
CREATE TABLE IF NOT EXISTS OPS.SCHEMA_EVOLUTION_LOG (
    TABLE_NAME VARCHAR NOT NULL,
    COLUMN_NAME VARCHAR NOT NULL,
    COLUMN_TYPE VARCHAR NOT NULL,
    SOURCE_FILE VARCHAR NOT NULL COMMENT 'First candidate file whose header contained the column.',
    LOAD_BATCH_ID VARCHAR NOT NULL,
    DETECTED_AT TIMESTAMP_TZ NOT NULL
)
COMMENT = 'Columns added to RAW tables by managed schema evolution in OPS.SP_LOAD_SOURCE.';

-- Operator retractions (spec 3.2): events that passed the contract gate but must not be used.
-- Written only by OPS.SP_RETRACT_EVENT; RETRACTED_AT comes from the serialised CDC clock so
-- incremental models can use it as a watermark.
CREATE TABLE IF NOT EXISTS OPS.EVENT_RETRACTIONS (
    EVENT_ID VARCHAR NOT NULL,
    SOURCE VARCHAR NOT NULL COMMENT 'billing_events | product_usage_events (the dbt models filter on these).',
    OCCURRED_AT TIMESTAMP_TZ NOT NULL COMMENT 'Business time of the retracted event (dates to reprocess).',
    RETRACTED_AT TIMESTAMP_TZ NOT NULL,
    REASON VARCHAR NOT NULL,
    RETRACTED_BY VARCHAR NOT NULL,
    CONSTRAINT PK_EVENT_RETRACTIONS PRIMARY KEY (SOURCE, EVENT_ID) NOT ENFORCED
)
COMMENT = 'One row per retracted event; later copies of the event are quarantined as RETRACTED.';

-- Corrected lines submitted by an operator for OPS.SP_REPLAY_QUARANTINE (spec 3.2 replay).
-- Kept after use, so every replayed RAW line can be traced to who submitted which correction.
CREATE TABLE IF NOT EXISTS OPS.QUARANTINE_CORRECTIONS (
    SOURCE VARCHAR NOT NULL COMMENT 'billing_events | product_usage_events',
    QUARANTINE_ID VARCHAR NOT NULL,
    CORRECTED_LINE VARCHAR NOT NULL COMMENT 'Full replacement NDJSON line.',
    SUBMITTED_AT TIMESTAMP_TZ NOT NULL DEFAULT CURRENT_TIMESTAMP(),
    SUBMITTED_BY VARCHAR NOT NULL DEFAULT CURRENT_USER(),
    APPLIED_AT TIMESTAMP_TZ,
    REPLAY_BATCH_ID VARCHAR
)
COMMENT = 'Operator corrections consumed once by OPS.SP_REPLAY_QUARANTINE.';

-- Files selected by one OPS.SP_LOAD_SOURCE run. A table instead of a session object because
-- the procedure runs with owner's rights; rows are deleted when the run ends.
CREATE TRANSIENT TABLE IF NOT EXISTS OPS.LOAD_CANDIDATE_FILES (
    BATCH_ID VARCHAR NOT NULL,
    FILE_NAME VARCHAR NOT NULL COMMENT 'Path relative to RAW.LANDING_STAGE.',
    IS_LOADABLE BOOLEAN NOT NULL COMMENT 'FALSE: name has characters that cannot be put in a FILES list.',
    CHUNK_NO NUMBER(38, 0) COMMENT 'COPY and INFER_SCHEMA FILES lists hold at most 1000 names.',
    RETRY_SINGLE BOOLEAN NOT NULL COMMENT 'TRUE after the chunk COPY failed on a data error.',
    SKIP_REASON VARCHAR COMMENT 'Why a file is not loadable; becomes FILE_LOAD_AUDIT.FIRST_ERROR.'
)
DATA_RETENTION_TIME_IN_DAYS = 1
COMMENT = 'Working set of OPS.SP_LOAD_SOURCE; empty between runs.';

-- Stream consumption buffers. Transient (no Fail-safe; contents are empty after every
-- commit). Retention is pinned to 1 day so that a database clone AT a timestamp does not
-- fail on a table without Time Travel data.
CREATE TRANSIENT TABLE IF NOT EXISTS OPS.CDC_BUFFER_BILLING_EVENTS (
    _CDC_BATCH_ID VARCHAR NOT NULL,
    RAW_LINE VARCHAR NOT NULL,
    _SOURCE_FILE VARCHAR NOT NULL,
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) NOT NULL,
    _LOAD_BATCH_ID VARCHAR NOT NULL,
    _INGESTED_AT TIMESTAMP_TZ NOT NULL,
    PAYLOAD VARIANT,
    PAYLOAD_HASH VARCHAR NOT NULL,
    EVENT_ID VARCHAR,
    ERROR_CODE VARCHAR,
    ERROR_DETAIL VARCHAR,
    BATCH_COPY_RANK NUMBER(38, 0)
)
DATA_RETENTION_TIME_IN_DAYS = 1
COMMENT = 'Rows consumed from OPS.STRM_RAW_BILLING_EVENTS by one CDC transaction.';

CREATE TRANSIENT TABLE IF NOT EXISTS OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS (
    _CDC_BATCH_ID VARCHAR NOT NULL,
    RAW_LINE VARCHAR NOT NULL,
    _SOURCE_FILE VARCHAR NOT NULL,
    _SOURCE_FILE_ROW_NUMBER NUMBER(38, 0) NOT NULL,
    _LOAD_BATCH_ID VARCHAR NOT NULL,
    _INGESTED_AT TIMESTAMP_TZ NOT NULL,
    PAYLOAD VARIANT,
    PAYLOAD_HASH VARCHAR NOT NULL,
    EVENT_ID VARCHAR,
    ERROR_CODE VARCHAR,
    ERROR_DETAIL VARCHAR,
    BATCH_COPY_RANK NUMBER(38, 0)
)
DATA_RETENTION_TIME_IN_DAYS = 1
COMMENT = 'Rows consumed from OPS.STRM_RAW_PRODUCT_USAGE_EVENTS by one CDC transaction.';

-- CDC_OUTCOME (INSERT | DUPLICATE | QUARANTINE) is decided once, when the stream is read, so the
-- audit counts each outcome independently instead of deriving duplicates as a remainder.
ALTER TABLE OPS.CDC_BUFFER_BILLING_EVENTS ADD COLUMN IF NOT EXISTS CDC_OUTCOME VARCHAR;
ALTER TABLE OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS ADD COLUMN IF NOT EXISTS CDC_OUTCOME VARCHAR;
