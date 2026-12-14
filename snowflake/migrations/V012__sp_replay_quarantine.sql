-- Quarantine replay after a fix in the CDC contract checks (for example a currency added to
-- the allowed list). Replayed lines go back through RAW and the stream so that CLEAN keeps a
-- single writer and the normal dedup, conflict and audit rules apply.
--
-- Idempotency: rows are first tagged RESOLVED with a unique REPLAYED:<batch> marker and only
-- the tagged rows are copied to RAW, in one transaction, so a row is replayed at most once.
-- If a replayed line still fails, CDC writes a new unresolved quarantine row (new
-- _LOAD_BATCH_ID), which can be replayed after the next fix. If its EVENT_ID reached CLEAN in
-- the meantime, the MERGE skips it (same hash) or reports PAYLOAD_CONFLICT (different hash).
--
-- Not replayable: PAYLOAD_CONFLICT (replaying cannot change the outcome; resolve with
-- snowflake/operations/resolve_quarantine.sql). Repaired source data should be re-delivered as
-- a new file instead of edited here, so RAW stays a faithful record of deliveries.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE PROCEDURE OPS.SP_REPLAY_QUARANTINE(
    SOURCE_NAME VARCHAR,
    ERROR_CODE_FILTER VARCHAR,
    QUARANTINED_FROM TIMESTAMP_TZ,
    QUARANTINED_TO TIMESTAMP_TZ,
    DRY_RUN BOOLEAN DEFAULT TRUE
)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Re-inserts unresolved quarantined lines into RAW (DRY_RUN defaults to TRUE).'
AS
$$
DECLARE
    src VARCHAR;
    error_code_u VARCHAR;
    raw_table VARCHAR;
    quarantine_table VARCHAR;
    replay_batch_id VARCHAR;
    resolution_tag VARCHAR;
    replay_started_at TIMESTAMP_TZ;
    candidates NUMBER DEFAULT 0;
    replayed NUMBER DEFAULT 0;
    count_sql VARCHAR;
    mark_sql VARCHAR;
    insert_sql VARCHAR;
    unknown_source EXCEPTION (-20121, 'SP_REPLAY_QUARANTINE: SOURCE_NAME must be billing or usage.');
    invalid_filter EXCEPTION (
        -20122, 'SP_REPLAY_QUARANTINE: ERROR_CODE_FILTER must be INVALID_JSON or CONTRACT_VIOLATION; set both bounds.'
    );
BEGIN
    src := LOWER(TRIM(SOURCE_NAME));
    error_code_u := UPPER(TRIM(ERROR_CODE_FILTER));
    CASE (src)
        WHEN 'billing' THEN
            raw_table := 'RAW.BILLING_EVENTS';
            quarantine_table := 'QUARANTINE.BILLING_EVENTS_REJECTED';
        WHEN 'usage' THEN
            raw_table := 'RAW.PRODUCT_USAGE_EVENTS';
            quarantine_table := 'QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED';
        ELSE
            RAISE unknown_source;
    END CASE;
    IF (error_code_u IS NULL OR error_code_u NOT IN ('INVALID_JSON', 'CONTRACT_VIOLATION')
        OR QUARANTINED_FROM IS NULL OR QUARANTINED_TO IS NULL) THEN
        RAISE invalid_filter;
    END IF;

    count_sql := 'SELECT COUNT(*) FROM ' || quarantine_table
        || ' WHERE RESOLVED_AT IS NULL AND ERROR_CODE = ? AND QUARANTINED_AT >= ? AND QUARANTINED_AT < ?';
    EXECUTE IMMEDIATE :count_sql USING (error_code_u, QUARANTINED_FROM, QUARANTINED_TO);
    SELECT $1 INTO :candidates FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

    -- A NULL DRY_RUN is treated as a dry run: replay only on an explicit FALSE.
    IF (COALESCE(DRY_RUN, TRUE) OR candidates = 0) THEN
        RETURN OBJECT_CONSTRUCT('dry_run', COALESCE(DRY_RUN, TRUE), 'source', src, 'error_code', error_code_u,
            'candidates', candidates);
    END IF;

    replay_batch_id := 'REPLAY-' || UUID_STRING();
    resolution_tag := 'REPLAYED:' || replay_batch_id;
    replay_started_at := CURRENT_TIMESTAMP();

    BEGIN TRANSACTION;

    mark_sql := 'UPDATE ' || quarantine_table
        || ' SET RESOLVED_AT = CURRENT_TIMESTAMP(), RESOLUTION = ?'
        || ' WHERE RESOLVED_AT IS NULL AND ERROR_CODE = ? AND QUARANTINED_AT >= ? AND QUARANTINED_AT < ?';
    EXECUTE IMMEDIATE :mark_sql USING (resolution_tag, error_code_u, QUARANTINED_FROM, QUARANTINED_TO);

    insert_sql := 'INSERT INTO ' || raw_table
        || ' (RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _SOURCE_FILE_CONTENT_KEY,'
        || ' _SOURCE_FILE_LAST_MODIFIED, _LOAD_BATCH_ID, _INGESTED_AT)'
        || ' SELECT RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, NULL, NULL, ?, CURRENT_TIMESTAMP()'
        || ' FROM ' || quarantine_table || ' WHERE RESOLUTION = ?';
    EXECUTE IMMEDIATE :insert_sql USING (replay_batch_id, resolution_tag);
    SELECT $1 INTO :replayed FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));

    INSERT INTO OPS.INGESTION_BATCHES (
        BATCH_ID, SOURCE, STARTED_AT, FINISHED_AT, STATUS, FILES_SEEN, FILES_LOADED,
        FILES_SKIPPED, FILES_FAILED, ROWS_LOADED
    )
    VALUES (
        :replay_batch_id, :src, :replay_started_at, CURRENT_TIMESTAMP(), 'SUCCEEDED', 0, 0, 0, 0,
        :replayed
    );

    COMMIT;

    RETURN OBJECT_CONSTRUCT('dry_run', FALSE, 'source', src, 'error_code', error_code_u,
        'replay_batch_id', replay_batch_id, 'rows_replayed', replayed);
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;
