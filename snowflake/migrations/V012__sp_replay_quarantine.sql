-- Quarantine replay (spec 3.2). An operator submits a full corrected line per quarantine record
-- into OPS.QUARANTINE_CORRECTIONS (snowflake/operations/replay_quarantine.sql); this procedure
-- appends each corrected line to RAW so that it goes through the stream and the normal CDC gate,
-- dedup and conflict rules. CLEAN keeps a single writer.
--
-- A replayed RAW row keeps the original _SOURCE_FILE and _SOURCE_FILE_ROW_NUMBER, gets
-- _LOAD_BATCH_ID = 'replay-<uuid>' (so its RAW row identity is new) and
-- _REPLAY_OF_QUARANTINE_ID. The original quarantine record stays, with RESOLUTION = 'REPLAYED'.
-- If the corrected line fails again, CDC writes a new quarantine record for the replay row.
--
-- Idempotency and concurrency: the run takes the per-source CDC lock (serialised with CDC and
-- SP_RETRACT_EVENT), claims the unapplied corrections by stamping REPLAY_BATCH_ID, and only
-- replays records that are still unresolved, all in one transaction. Corrections whose record
-- is no longer unresolved are consumed without effect (REPLAY_BATCH_ID = 'SKIPPED_NOT_PENDING').
-- Dismissal without replay is snowflake/operations/resolve_quarantine.sql.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- Signature before the corrections table existed; dropped so that no caller keeps using it.
DROP PROCEDURE IF EXISTS OPS.SP_REPLAY_QUARANTINE(VARCHAR, VARCHAR, TIMESTAMP_TZ, TIMESTAMP_TZ, BOOLEAN);

CREATE OR REPLACE PROCEDURE OPS.SP_REPLAY_QUARANTINE(
    SOURCE_NAME VARCHAR,
    DRY_RUN BOOLEAN DEFAULT TRUE
)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Appends submitted corrections to RAW as replay-<uuid> and resolves the records (DRY_RUN defaults to TRUE).'
AS
$$
DECLARE
    src VARCHAR;
    load_source VARCHAR;
    raw_table VARCHAR;
    quarantine_table VARCHAR;
    lock_table VARCHAR;
    replay_batch_id VARCHAR;
    started_at TIMESTAMP_TZ;
    claimed NUMBER DEFAULT 0;
    pending NUMBER DEFAULT 0;
    ambiguous NUMBER DEFAULT 0;
    replayed NUMBER DEFAULT 0;
    unknown_source EXCEPTION (-20121, 'SP_REPLAY_QUARANTINE: SOURCE_NAME must be billing_events or product_usage_events.');
    ambiguous_corrections EXCEPTION (
        -20122, 'SP_REPLAY_QUARANTINE: several corrections target one QUARANTINE_ID or one source file row; keep one.'
    );
BEGIN
    src := CASE LOWER(TRIM(SOURCE_NAME))
        WHEN 'billing' THEN 'billing_events'
        WHEN 'billing_events' THEN 'billing_events'
        WHEN 'usage' THEN 'product_usage_events'
        WHEN 'product' THEN 'product_usage_events'
        WHEN 'product_usage_events' THEN 'product_usage_events'
    END;
    IF (src IS NULL) THEN
        RAISE unknown_source;
    END IF;
    load_source := IFF(src = 'billing_events', 'billing', 'usage');
    raw_table := 'RAW.' || UPPER(src);
    quarantine_table := 'QUARANTINE.' || UPPER(src) || '_REJECTED';
    lock_table := 'OPS.CDC_LOCK_' || UPPER(src);
    replay_batch_id := 'replay-' || UUID_STRING();

    BEGIN TRANSACTION;

    UPDATE IDENTIFIER(:lock_table)
    SET LAST_LOCKED_AT = CURRENT_TIMESTAMP(), LAST_CDC_BATCH_ID = :replay_batch_id;
    started_at := CURRENT_TIMESTAMP();

    -- Claim: later statements of this transaction work on exactly these corrections, even if
    -- an operator submits more while the run is in progress.
    UPDATE OPS.QUARANTINE_CORRECTIONS
    SET REPLAY_BATCH_ID = :replay_batch_id
    WHERE SOURCE = :src AND APPLIED_AT IS NULL AND REPLAY_BATCH_ID IS NULL;
    claimed := SQLROWCOUNT;

    -- Two corrections for one record, or for two records of the same source file row (the same
    -- file loaded twice), would produce two RAW rows with one identity.
    SELECT COUNT(*)
    INTO :ambiguous
    FROM (
        SELECT q._SOURCE_FILE, q._SOURCE_FILE_ROW_NUMBER
        FROM OPS.QUARANTINE_CORRECTIONS AS c
        INNER JOIN IDENTIFIER(:quarantine_table) AS q
            ON c.QUARANTINE_ID = q.QUARANTINE_ID
        WHERE c.REPLAY_BATCH_ID = :replay_batch_id AND q.RESOLVED_AT IS NULL
        GROUP BY q._SOURCE_FILE, q._SOURCE_FILE_ROW_NUMBER
        HAVING COUNT(*) > 1
    );
    IF (ambiguous > 0) THEN
        RAISE ambiguous_corrections;
    END IF;

    SELECT COUNT(*)
    INTO :pending
    FROM OPS.QUARANTINE_CORRECTIONS AS c
    INNER JOIN IDENTIFIER(:quarantine_table) AS q
        ON c.QUARANTINE_ID = q.QUARANTINE_ID
    WHERE c.REPLAY_BATCH_ID = :replay_batch_id AND q.RESOLVED_AT IS NULL;

    IF (DRY_RUN) THEN
        ROLLBACK;
        RETURN OBJECT_CONSTRUCT(
            'dry_run', TRUE, 'source', src, 'corrections_submitted', claimed,
            'would_replay', pending, 'not_pending', claimed - pending
        );
    END IF;

    UPDATE OPS.QUARANTINE_CORRECTIONS AS c
    SET APPLIED_AT = :started_at, REPLAY_BATCH_ID = 'SKIPPED_NOT_PENDING'
    WHERE
        c.REPLAY_BATCH_ID = :replay_batch_id
        AND NOT EXISTS (
            SELECT 1
            FROM IDENTIFIER(:quarantine_table) AS q
            WHERE q.QUARANTINE_ID = c.QUARANTINE_ID AND q.RESOLVED_AT IS NULL
        );

    INSERT INTO IDENTIFIER(:raw_table) (
        RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _SOURCE_FILE_CONTENT_KEY,
        _SOURCE_FILE_LAST_MODIFIED, _LOAD_BATCH_ID, _INGESTED_AT, _REPLAY_OF_QUARANTINE_ID
    )
    SELECT
        c.CORRECTED_LINE,
        q._SOURCE_FILE,
        q._SOURCE_FILE_ROW_NUMBER,
        NULL,
        NULL,
        :replay_batch_id,
        :started_at,
        q.QUARANTINE_ID
    FROM OPS.QUARANTINE_CORRECTIONS AS c
    INNER JOIN IDENTIFIER(:quarantine_table) AS q
        ON c.QUARANTINE_ID = q.QUARANTINE_ID
    WHERE c.REPLAY_BATCH_ID = :replay_batch_id AND q.RESOLVED_AT IS NULL;
    replayed := SQLROWCOUNT;

    UPDATE IDENTIFIER(:quarantine_table) AS q
    SET RESOLVED_AT = :started_at, RESOLUTION = 'REPLAYED'
    WHERE
        q.RESOLVED_AT IS NULL
        AND q.QUARANTINE_ID IN (
            SELECT c.QUARANTINE_ID
            FROM OPS.QUARANTINE_CORRECTIONS AS c
            WHERE c.REPLAY_BATCH_ID = :replay_batch_id
        );

    UPDATE OPS.QUARANTINE_CORRECTIONS
    SET APPLIED_AT = :started_at
    WHERE REPLAY_BATCH_ID = :replay_batch_id;

    IF (replayed > 0) THEN
        INSERT INTO OPS.INGESTION_BATCHES (
            BATCH_ID, SOURCE, STARTED_AT, FINISHED_AT, STATUS, FILES_SEEN, FILES_LOADED,
            FILES_SKIPPED, FILES_FAILED, ROWS_LOADED
        )
        VALUES (
            :replay_batch_id, :load_source, :started_at, CURRENT_TIMESTAMP(), 'SUCCEEDED', 0, 0, 0, 0, :replayed
        );
    END IF;

    COMMIT;

    RETURN OBJECT_CONSTRUCT(
        'dry_run', FALSE, 'source', src, 'replay_batch_id', IFF(replayed > 0, replay_batch_id, NULL),
        'replayed', replayed, 'not_pending', claimed - replayed,
        'next_step', 'run the CDC task (or wait for it) to move the replayed rows'
    );
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;

-- Operator procedure: no grant on purpose. Replay is an operator decision, so only
-- SRP_<% env %>_OWNER may call it, never the role that runs the scheduled tasks. The revoke
-- removes USAGE that environments created before this rule received through Terraform's former
-- ON ALL / ON FUTURE PROCEDURES grants; it succeeds when there is nothing to revoke.
REVOKE USAGE ON PROCEDURE OPS.SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)
FROM DATABASE ROLE SRP_<% env %>.RAW_RW;
