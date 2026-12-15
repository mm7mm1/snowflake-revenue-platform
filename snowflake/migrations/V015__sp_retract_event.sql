-- Operator retraction (spec 3.2): the only sanctioned way to remove a CLEAN row. For a record
-- that passed the contract gate but is wrong and will not be corrected by the provider.
--
-- Under the per-source CDC lock and in one transaction:
--   1. the CLEAN row is copied to quarantine with ERROR_CODE 'RETRACTED', resolved as DISMISSED
--      (the retraction is the operator's final decision), RAW_LINE taken from RAW by the RAW
--      row identity (falls back to the stored PAYLOAD for rows loaded before CLEAN carried
--      _LOAD_BATCH_ID, which ERROR_DETAIL then says)
--   2. OPS.EVENT_RETRACTIONS gets a row; incremental dbt models read it as a change source
--      (RETRACTED_AT is its own monotonic clock, OCCURRED_AT the date to reprocess)
--   3. the CLEAN row is deleted
-- Later copies of a retracted EVENT_ID are quarantined as RETRACTED by the CDC procedures.
-- Idempotent per event: a second call returns the existing retraction and changes nothing.
-- Mirrors retract_event in src/srp/local/cdc.py.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE PROCEDURE OPS.SP_RETRACT_EVENT(
    EVENT_ID VARCHAR,
    SOURCE_NAME VARCHAR,
    REASON VARCHAR
)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Moves one CLEAN row to quarantine as RETRACTED and logs it in OPS.EVENT_RETRACTIONS.'
AS
$$
DECLARE
    target_event_id VARCHAR;
    src VARCHAR;
    clean_table VARCHAR;
    raw_table VARCHAR;
    quarantine_table VARCHAR;
    lock_table VARCHAR;
    retract_batch_id VARCHAR;
    retracted_at TIMESTAMP_TZ;
    retracted_by VARCHAR;
    previous_retraction TIMESTAMP_TZ;
    occurred_at TIMESTAMP_TZ;
    clean_rows NUMBER DEFAULT 0;
    deleted_rows NUMBER DEFAULT 0;
    invalid_arguments EXCEPTION (
        -20141, 'SP_RETRACT_EVENT: EVENT_ID and REASON are required; SOURCE_NAME is billing_events or product_usage_events.'
    );
    not_in_clean EXCEPTION (-20142, 'SP_RETRACT_EVENT: EVENT_ID is not in the CLEAN table; nothing to retract.');
    delete_mismatch EXCEPTION (-20143, 'SP_RETRACT_EVENT: CLEAN delete did not remove exactly one row; rolled back.');
BEGIN
    target_event_id := TRIM(EVENT_ID);
    src := CASE LOWER(TRIM(SOURCE_NAME))
        WHEN 'billing' THEN 'billing_events'
        WHEN 'billing_events' THEN 'billing_events'
        WHEN 'usage' THEN 'product_usage_events'
        WHEN 'product' THEN 'product_usage_events'
        WHEN 'product_usage_events' THEN 'product_usage_events'
    END;
    IF (src IS NULL OR COALESCE(target_event_id, '') = '' OR COALESCE(TRIM(REASON), '') = '') THEN
        RAISE invalid_arguments;
    END IF;
    clean_table := 'CLEAN.' || UPPER(src);
    raw_table := 'RAW.' || UPPER(src);
    quarantine_table := 'QUARANTINE.' || UPPER(src) || '_REJECTED';
    lock_table := 'OPS.CDC_LOCK_' || UPPER(src);
    retract_batch_id := 'retract-' || UUID_STRING();
    retracted_by := CURRENT_USER();

    BEGIN TRANSACTION;

    UPDATE IDENTIFIER(:lock_table)
    SET LAST_LOCKED_AT = CURRENT_TIMESTAMP(), LAST_CDC_BATCH_ID = :retract_batch_id;
    -- After the lock, so RETRACTED_AT is later than every committed CDC batch and retraction.
    retracted_at := CURRENT_TIMESTAMP();

    SELECT MAX(r.RETRACTED_AT)
    INTO :previous_retraction
    FROM OPS.EVENT_RETRACTIONS AS r
    WHERE r.SOURCE = :src AND r.EVENT_ID = :target_event_id;
    IF (previous_retraction IS NOT NULL) THEN
        ROLLBACK;
        RETURN OBJECT_CONSTRUCT(
            'event_id', target_event_id, 'source', src, 'already_retracted', TRUE,
            'retracted_at', previous_retraction
        );
    END IF;

    SELECT COUNT(*), MAX(c.OCCURRED_AT)
    INTO :clean_rows, :occurred_at
    FROM IDENTIFIER(:clean_table) AS c
    WHERE c.EVENT_ID = :target_event_id;
    IF (clean_rows <> 1) THEN
        RAISE not_in_clean;
    END IF;

    INSERT INTO IDENTIFIER(:quarantine_table) (
        QUARANTINE_ID, RAW_LINE, ERROR_CODE, ERROR_DETAIL, EVENT_ID, _SOURCE_FILE,
        _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID, _CDC_BATCH_ID, QUARANTINED_AT, RESOLVED_AT, RESOLUTION
    )
    SELECT
        OPS.UDF_QUARANTINE_ID(
            COALESCE(c._LOAD_BATCH_ID, 'unknown'), c._SOURCE_FILE, c._SOURCE_FILE_ROW_NUMBER, 'RETRACTED'
        ),
        COALESCE(r.RAW_LINE, TO_JSON(c.PAYLOAD)),
        'RETRACTED',
        'retracted by ' || :retracted_by || ': ' || :REASON
        || IFF(r.RAW_LINE IS NULL, ' (RAW_LINE rebuilt from CLEAN.PAYLOAD; RAW row not found)', ''),
        c.EVENT_ID,
        c._SOURCE_FILE,
        c._SOURCE_FILE_ROW_NUMBER,
        COALESCE(c._LOAD_BATCH_ID, 'unknown'),
        :retract_batch_id,
        :retracted_at,
        :retracted_at,
        'DISMISSED'
    FROM IDENTIFIER(:clean_table) AS c
    LEFT JOIN IDENTIFIER(:raw_table) AS r
        ON
            c._LOAD_BATCH_ID = r._LOAD_BATCH_ID
            AND c._SOURCE_FILE = r._SOURCE_FILE
            AND c._SOURCE_FILE_ROW_NUMBER = r._SOURCE_FILE_ROW_NUMBER
    WHERE c.EVENT_ID = :target_event_id
    QUALIFY ROW_NUMBER() OVER (ORDER BY r._INGESTED_AT) = 1;

    INSERT INTO OPS.EVENT_RETRACTIONS (EVENT_ID, SOURCE, OCCURRED_AT, RETRACTED_AT, REASON, RETRACTED_BY)
    VALUES (:target_event_id, :src, :occurred_at, :retracted_at, :REASON, :retracted_by);

    DELETE FROM IDENTIFIER(:clean_table) AS c
    WHERE c.EVENT_ID = :target_event_id;
    deleted_rows := SQLROWCOUNT;
    IF (deleted_rows <> 1) THEN
        RAISE delete_mismatch;
    END IF;

    COMMIT;

    RETURN OBJECT_CONSTRUCT(
        'event_id', target_event_id, 'source', src, 'already_retracted', FALSE,
        'occurred_at', occurred_at, 'retracted_at', retracted_at,
        'next_step', 'the next dbt run reprocesses the dates of occurred_at'
    );
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;

-- Operator procedure: no grant on purpose. Retraction is an operator decision, so only
-- SRP_<% env %>_OWNER may call it, never the role that runs the scheduled tasks. The revoke
-- removes USAGE that environments created before this rule received through Terraform's former
-- ON ALL / ON FUTURE PROCEDURES grants; it succeeds when there is nothing to revoke.
REVOKE USAGE ON PROCEDURE OPS.SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)
FROM DATABASE ROLE SRP_<% env %>.RAW_RW;
