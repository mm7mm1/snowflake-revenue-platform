-- RAW -> CLEAN CDC for product usage events. Same transaction structure, outcome rules and
-- guarantees as OPS.SP_CDC_PRODUCT_USAGE_EVENTS (see V009 header); only the contract gate (spec 3.2
-- table, usage row) and the target columns differ. Mirrors src/srp/local/contract.py.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE PROCEDURE OPS.SP_CDC_PRODUCT_USAGE_EVENTS()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Stream -> CLEAN.PRODUCT_USAGE_EVENTS + QUARANTINE, one transaction. See V009 header.'
AS
$$
DECLARE
    cdc_batch_id VARCHAR;
    run_started_at TIMESTAMP_TZ;
    processed_at TIMESTAMP_TZ;
    rows_read NUMBER DEFAULT 0;
    rows_inserted NUMBER DEFAULT 0;
    rows_to_insert NUMBER DEFAULT 0;
    rows_quarantined NUMBER DEFAULT 0;
    rows_duplicate NUMBER DEFAULT 0;
    error_text VARCHAR;
    cdc_identity_violation EXCEPTION (
        -20132, 'SP_CDC_PRODUCT_USAGE_EVENTS: rows read <> inserted + duplicate + quarantined; rolled back.'
    );
BEGIN
    cdc_batch_id := UUID_STRING();
    run_started_at := CURRENT_TIMESTAMP();

    BEGIN TRANSACTION;

    UPDATE OPS.CDC_LOCK_PRODUCT_USAGE_EVENTS
    SET LAST_LOCKED_AT = CURRENT_TIMESTAMP(), LAST_CDC_BATCH_ID = :cdc_batch_id;

    -- Taken after the lock: a waiting run therefore gets a later timestamp than the run it
    -- waited for.
    processed_at := CURRENT_TIMESTAMP();

    -- The only statement that reads the stream. Its offset advances at COMMIT.
    INSERT INTO OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS (
        _CDC_BATCH_ID, RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID,
        _INGESTED_AT, PAYLOAD, PAYLOAD_HASH, EVENT_ID, ERROR_CODE, ERROR_DETAIL, BATCH_COPY_RANK,
        CDC_OUTCOME
    )
    WITH stream_rows AS (
        SELECT
            s.RAW_LINE,
            s._SOURCE_FILE,
            s._SOURCE_FILE_ROW_NUMBER,
            s._LOAD_BATCH_ID,
            s._INGESTED_AT,
            s.METADATA$ROW_ID AS row_key,
            TRY_PARSE_JSON(s.RAW_LINE) AS p,
            SHA2(s.RAW_LINE, 256) AS payload_hash
        FROM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS AS s
    ),

    -- IFF(<rule holds>, NULL, '<message>'); ARRAY_CONSTRUCT_COMPACT drops satisfied rules.
    checked AS (
        SELECT
            sr.*,
            ARRAY_CONSTRUCT_COMPACT(
                IFF(IS_OBJECT(sr.p), NULL, 'event is not a JSON object'),
                IFF(OPS.UDF_IS_STR(sr.p:event_id), NULL, 'event_id: missing or not a non-empty string'),
                IFF(OPS.UDF_IS_STR(sr.p:customer_id), NULL, 'customer_id: missing or not a non-empty string'),
                IFF(
                    OPS.UDF_IS_IN(sr.p:event_name, ARRAY_CONSTRUCT(
                        'login', 'dashboard_viewed', 'report_created', 'export_run', 'api_call'
                    )),
                    NULL, 'event_name: not one of the 5 known names'
                ),
                IFF(OPS.UDF_IS_TS(sr.p:occurred_at), NULL, 'occurred_at: not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(OPS.UDF_IS_STR(sr.p:user_id), NULL, 'user_id: missing or not a non-empty string'),
                IFF(OPS.UDF_IS_TS(sr.p:received_at), NULL, 'received_at: not YYYY-MM-DDTHH:MI:SSZ'),
                -- duration_ms is optional; when present and not null it must be an integer >= 0.
                IFF(
                    NOT COALESCE(IS_OBJECT(sr.p:properties), FALSE)
                    OR OPS.UDF_IS_ABSENT(sr.p:properties:duration_ms)
                    OR OPS.UDF_IS_INT(sr.p:properties:duration_ms, 0, NULL),
                    NULL, 'properties.duration_ms: not an integer >= 0'
                )
            ) AS violations
        FROM stream_rows AS sr
    ),

    classified AS (
        SELECT
            c.*,
            IFF(IS_OBJECT(c.p), AS_VARCHAR(c.p:event_id), NULL) AS event_id,
            CASE
                WHEN c.p IS NULL THEN 'INVALID_JSON'
                WHEN ARRAY_SIZE(c.violations) > 0 THEN 'CONTRACT_VIOLATION'
            END AS gate_error
        FROM checked AS c
    ),

    ranked AS (
        SELECT
            cl.*,
            ROW_NUMBER() OVER (
                PARTITION BY cl.gate_error IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS copy_rank,
            FIRST_VALUE(cl.payload_hash) OVER (
                PARTITION BY cl.gate_error IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS first_copy_hash,
            FIRST_VALUE(cl._SOURCE_FILE || ':' || cl._SOURCE_FILE_ROW_NUMBER) OVER (
                PARTITION BY cl.gate_error IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS first_copy_location
        FROM classified AS cl
    ),

    resolved AS (
        SELECT
            r.*,
            ce.PAYLOAD_HASH AS clean_hash,
            ce._CDC_BATCH_ID || ' (' || ce._SOURCE_FILE || ':' || ce._SOURCE_FILE_ROW_NUMBER || ')' AS clean_ref,
            er.RETRACTED_AT AS retracted_at,
            er.REASON AS retraction_reason,
            CASE
                WHEN r.gate_error IS NOT NULL THEN r.gate_error
                WHEN er.EVENT_ID IS NOT NULL THEN 'RETRACTED'
                WHEN ce.EVENT_ID IS NOT NULL AND r.payload_hash <> ce.PAYLOAD_HASH THEN 'PAYLOAD_CONFLICT'
                WHEN ce.EVENT_ID IS NULL AND r.copy_rank > 1 AND r.payload_hash <> r.first_copy_hash
                    THEN 'PAYLOAD_CONFLICT'
            END AS error_code
        FROM ranked AS r
        LEFT JOIN CLEAN.PRODUCT_USAGE_EVENTS AS ce
            ON r.gate_error IS NULL AND r.event_id = ce.EVENT_ID
        LEFT JOIN OPS.EVENT_RETRACTIONS AS er
            ON r.gate_error IS NULL AND r.event_id = er.EVENT_ID AND er.SOURCE = 'product_usage_events'
    )

    SELECT
        :cdc_batch_id,
        RAW_LINE,
        _SOURCE_FILE,
        _SOURCE_FILE_ROW_NUMBER,
        _LOAD_BATCH_ID,
        _INGESTED_AT,
        p,
        payload_hash,
        event_id,
        error_code,
        CASE
            WHEN error_code = 'INVALID_JSON' THEN 'TRY_PARSE_JSON returned NULL'
            WHEN error_code = 'CONTRACT_VIOLATION' THEN ARRAY_TO_STRING(violations, '; ')
            WHEN error_code = 'RETRACTED'
                THEN 'event_id retracted at ' || TO_VARCHAR(retracted_at) || ': ' || retraction_reason
            WHEN error_code = 'PAYLOAD_CONFLICT' AND clean_hash IS NOT NULL
                THEN 'payload hash differs from CLEAN row of cdc batch ' || clean_ref
            WHEN error_code = 'PAYLOAD_CONFLICT'
                THEN 'payload hash differs from first copy in this batch (' || first_copy_location || ')'
        END,
        IFF(gate_error IS NULL, copy_rank, NULL),
        CASE
            WHEN error_code IS NOT NULL THEN 'QUARANTINE'
            WHEN clean_hash IS NULL AND copy_rank = 1 THEN 'INSERT'
            ELSE 'DUPLICATE'
        END
    FROM resolved;

    -- Idempotent on QUARANTINE_ID: re-processing the same RAW row (stale stream recovery) adds
    -- nothing; the same RAW row read twice in one batch is written once.
    INSERT INTO QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED (
        QUARANTINE_ID, RAW_LINE, ERROR_CODE, ERROR_DETAIL, EVENT_ID, _SOURCE_FILE,
        _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID, _CDC_BATCH_ID, QUARANTINED_AT
    )
    SELECT
        OPS.UDF_QUARANTINE_ID(b._LOAD_BATCH_ID, b._SOURCE_FILE, b._SOURCE_FILE_ROW_NUMBER, b.ERROR_CODE),
        b.RAW_LINE,
        b.ERROR_CODE,
        b.ERROR_DETAIL,
        b.EVENT_ID,
        b._SOURCE_FILE,
        b._SOURCE_FILE_ROW_NUMBER,
        b._LOAD_BATCH_ID,
        :cdc_batch_id,
        :processed_at
    FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS AS b
    WHERE
        b._CDC_BATCH_ID = :cdc_batch_id
        AND b.CDC_OUTCOME = 'QUARANTINE'
        AND NOT EXISTS (
            SELECT 1
            FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED AS q
            WHERE q.QUARANTINE_ID = OPS.UDF_QUARANTINE_ID(
                b._LOAD_BATCH_ID, b._SOURCE_FILE, b._SOURCE_FILE_ROW_NUMBER, b.ERROR_CODE
            )
        )
    QUALIFY ROW_NUMBER() OVER (
        PARTITION BY b._LOAD_BATCH_ID, b._SOURCE_FILE, b._SOURCE_FILE_ROW_NUMBER, b.ERROR_CODE
        ORDER BY b._INGESTED_AT
    ) = 1;

    MERGE INTO CLEAN.PRODUCT_USAGE_EVENTS AS tgt
    USING (
        SELECT
            b.EVENT_ID,
            AS_VARCHAR(b.PAYLOAD:event_name) AS event_name,
            OPS.UDF_TS(b.PAYLOAD:occurred_at) AS occurred_at,
            OPS.UDF_TS(b.PAYLOAD:received_at) AS received_at,
            AS_VARCHAR(b.PAYLOAD:customer_id) AS customer_id,
            AS_VARCHAR(b.PAYLOAD:user_id) AS user_id,
            b.PAYLOAD,
            b.PAYLOAD_HASH,
            b._SOURCE_FILE,
            b._SOURCE_FILE_ROW_NUMBER,
            b._INGESTED_AT,
            b._LOAD_BATCH_ID
        FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS AS b
        WHERE
            b._CDC_BATCH_ID = :cdc_batch_id
            AND b.CDC_OUTCOME = 'INSERT'
    ) AS src
        ON tgt.EVENT_ID = src.EVENT_ID
    WHEN NOT MATCHED THEN INSERT (
        EVENT_ID, EVENT_NAME, OCCURRED_AT, RECEIVED_AT, CUSTOMER_ID, USER_ID, PAYLOAD,
        PAYLOAD_HASH, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _INGESTED_AT, _CDC_BATCH_ID,
        _CDC_PROCESSED_AT, _LOAD_BATCH_ID
    ) VALUES (
        src.EVENT_ID, src.event_name, src.occurred_at, src.received_at, src.customer_id,
        src.user_id, src.PAYLOAD, src.PAYLOAD_HASH, src._SOURCE_FILE, src._SOURCE_FILE_ROW_NUMBER,
        src._INGESTED_AT, :cdc_batch_id, :processed_at, src._LOAD_BATCH_ID
    );
    rows_inserted := SQLROWCOUNT;

    -- Each outcome is counted from its own classification, and the MERGE row count is checked
    -- against the planned inserts, so the identity below can actually fail.
    SELECT
        COUNT(*),
        COUNT_IF(CDC_OUTCOME = 'QUARANTINE'),
        COUNT_IF(CDC_OUTCOME = 'DUPLICATE'),
        COUNT_IF(CDC_OUTCOME = 'INSERT')
    INTO :rows_read, :rows_quarantined, :rows_duplicate, :rows_to_insert
    FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS
    WHERE _CDC_BATCH_ID = :cdc_batch_id;

    IF (rows_inserted <> rows_to_insert OR rows_read <> rows_inserted + rows_duplicate + rows_quarantined) THEN
        RAISE cdc_identity_violation;
    END IF;

    INSERT INTO OPS.CDC_RUNS (
        CDC_BATCH_ID, SOURCE, STARTED_AT, FINISHED_AT, ROWS_READ, ROWS_INSERTED,
        ROWS_DUPLICATE, ROWS_QUARANTINED, STATUS
    )
    VALUES (
        :cdc_batch_id, 'usage', :run_started_at, CURRENT_TIMESTAMP(), :rows_read,
        :rows_inserted, :rows_duplicate, :rows_quarantined, 'SUCCEEDED'
    );

    DELETE FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS WHERE _CDC_BATCH_ID = :cdc_batch_id;

    COMMIT;

    RETURN OBJECT_CONSTRUCT(
        'cdc_batch_id', cdc_batch_id,
        'rows_read', rows_read,
        'rows_inserted', rows_inserted,
        'rows_duplicate', rows_duplicate,
        'rows_quarantined', rows_quarantined
    );
EXCEPTION
    WHEN OTHER THEN
        error_text := SQLERRM;
        ROLLBACK;
        INSERT INTO OPS.CDC_RUNS (CDC_BATCH_ID, SOURCE, STARTED_AT, FINISHED_AT, STATUS, ERROR_MESSAGE)
        VALUES (:cdc_batch_id, 'usage', :run_started_at, CURRENT_TIMESTAMP(), 'FAILED', LEFT(:error_text, 4000));
        RAISE;
END;
$$;

GRANT USAGE ON PROCEDURE OPS.SP_CDC_PRODUCT_USAGE_EVENTS() TO DATABASE ROLE SRP_<% env %>.RAW_RW;
