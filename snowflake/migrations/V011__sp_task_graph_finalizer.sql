-- Finalizer logic for scheduled task graphs. A partial load (one corrupt file) does not fail
-- any task by design, so TASK_HISTORY alone would show green; this procedure combines task
-- states with the batch and CDC audit rows into one status per graph run.
-- The task passes SYSTEM$TASK_RUNTIME_INFO values as arguments, so the procedure does not
-- depend on task context being visible inside a CALL.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE PROCEDURE OPS.SP_RECORD_TASK_GRAPH_RUN(
    SOURCE_NAME VARCHAR,
    ROOT_TASK_ID VARCHAR,
    GRAPH_SCHEDULED_AT VARCHAR,
    ROOT_TASK_NAME VARCHAR
)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Writes one OPS.TASK_GRAPH_RUNS row per graph run; called by finalizer tasks.'
AS
$$
DECLARE
    scheduled_at TIMESTAMP_LTZ;
    window_start TIMESTAMP_LTZ;
    tasks_succeeded NUMBER DEFAULT 0;
    tasks_failed NUMBER DEFAULT 0;
    tasks_other NUMBER DEFAULT 0;
    first_error VARCHAR;
    load_batch_id VARCHAR;
    load_status VARCHAR;
    cdc_batch_id VARCHAR;
    cdc_status VARCHAR;
    graph_status VARCHAR;
BEGIN
    scheduled_at := TRY_TO_TIMESTAMP_LTZ(GRAPH_SCHEDULED_AT);
    -- Manual calls (no task context) look back one hour.
    window_start := COALESCE(scheduled_at, DATEADD(HOUR, -1, CURRENT_TIMESTAMP()));

    IF (ROOT_TASK_ID IS NOT NULL AND scheduled_at IS NOT NULL) THEN
        -- Latest attempt per task; the finalizer itself is still EXECUTING and drops out.
        SELECT
            COUNT_IF(STATE = 'SUCCEEDED'),
            COUNT_IF(STATE IN ('FAILED', 'FAILED_AND_AUTO_SUSPENDED', 'CANCELLED')),
            COUNT_IF(STATE NOT IN ('SUCCEEDED', 'FAILED', 'FAILED_AND_AUTO_SUSPENDED', 'CANCELLED')),
            MIN_BY(ERROR_MESSAGE, IFF(ERROR_MESSAGE IS NULL, NULL, COMPLETED_TIME))
        INTO :tasks_succeeded, :tasks_failed, :tasks_other, :first_error
        FROM (
            SELECT
                NAME,
                STATE,
                ERROR_MESSAGE,
                COMPLETED_TIME
            FROM TABLE(INFORMATION_SCHEMA.TASK_HISTORY(
                SCHEDULED_TIME_RANGE_START => :scheduled_at,
                SCHEDULED_TIME_RANGE_END => CURRENT_TIMESTAMP(),
                ROOT_TASK_ID => :ROOT_TASK_ID,
                RESULT_LIMIT => 1000
            ))
            WHERE STATE <> 'EXECUTING'
            QUALIFY ROW_NUMBER() OVER (PARTITION BY NAME ORDER BY ATTEMPT_NUMBER DESC, SCHEDULED_TIME DESC) = 1
        );
    END IF;

    SELECT
        MAX_BY(BATCH_ID, STARTED_AT),
        MAX_BY(STATUS, STARTED_AT)
    INTO :load_batch_id, :load_status
    FROM OPS.INGESTION_BATCHES
    WHERE SOURCE = :SOURCE_NAME AND STARTED_AT >= :window_start;

    SELECT
        MAX_BY(CDC_BATCH_ID, STARTED_AT),
        MAX_BY(STATUS, STARTED_AT)
    INTO :cdc_batch_id, :cdc_status
    FROM OPS.CDC_RUNS
    WHERE SOURCE = :SOURCE_NAME AND STARTED_AT >= :window_start;

    graph_status := CASE
        WHEN tasks_failed > 0 THEN 'FAILED'
        WHEN load_status IS NULL OR load_status IN ('FAILED', 'RUNNING') THEN 'FAILED'
        WHEN cdc_status IS NULL OR cdc_status = 'FAILED' THEN 'FAILED'
        WHEN load_status = 'PARTIAL' THEN 'PARTIAL'
        ELSE 'SUCCEEDED'
    END;

    first_error := COALESCE(
        first_error,
        CASE
            WHEN load_status IS NULL THEN 'no ingestion batch recorded in this graph run'
            WHEN cdc_status IS NULL THEN 'no CDC run recorded in this graph run'
            WHEN load_status = 'PARTIAL' THEN 'load batch ' || load_batch_id || ' skipped failed files'
        END
    );

    INSERT INTO OPS.TASK_GRAPH_RUNS (
        ROOT_TASK_NAME, ROOT_TASK_ID, GRAPH_SCHEDULED_AT, SOURCE, TASKS_SUCCEEDED, TASKS_FAILED,
        TASKS_OTHER, LOAD_BATCH_ID, LOAD_STATUS, CDC_BATCH_ID, CDC_STATUS, STATUS,
        NEEDS_ATTENTION, FIRST_ERROR
    )
    VALUES (
        :ROOT_TASK_NAME, :ROOT_TASK_ID, :scheduled_at, :SOURCE_NAME, :tasks_succeeded,
        :tasks_failed, :tasks_other, :load_batch_id, :load_status, :cdc_batch_id, :cdc_status,
        :graph_status, :graph_status <> 'SUCCEEDED', LEFT(:first_error, 4000)
    );

    RETURN OBJECT_CONSTRUCT('status', graph_status, 'load_batch_id', load_batch_id, 'cdc_batch_id', cdc_batch_id);
END;
$$;

GRANT USAGE ON PROCEDURE OPS.SP_RECORD_TASK_GRAPH_RUN(VARCHAR, VARCHAR, VARCHAR, VARCHAR)
TO DATABASE ROLE SRP_<% env %>.RAW_RW;
