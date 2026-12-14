-- RAW -> CLEAN CDC for product usage events. Same transaction structure and guarantees as
-- OPS.SP_CDC_BILLING_EVENTS (see V009 header); only the contract checks and the target
-- columns differ.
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
    rows_quarantined NUMBER DEFAULT 0;
    rows_duplicate NUMBER DEFAULT 0;
    error_text VARCHAR;
BEGIN
    cdc_batch_id := UUID_STRING();
    run_started_at := CURRENT_TIMESTAMP();

    BEGIN TRANSACTION;

    UPDATE OPS.CDC_LOCKS
    SET LAST_LOCKED_AT = CURRENT_TIMESTAMP(), LAST_CDC_BATCH_ID = :cdc_batch_id
    WHERE SOURCE = 'usage';

    processed_at := CURRENT_TIMESTAMP();

    INSERT INTO OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS (
        _CDC_BATCH_ID, RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID,
        _INGESTED_AT, PAYLOAD, PAYLOAD_HASH, EVENT_ID, ERROR_CODE, ERROR_DETAIL, BATCH_COPY_RANK
    )
    WITH parsed AS (
        SELECT
            s.RAW_LINE,
            s._SOURCE_FILE,
            s._SOURCE_FILE_ROW_NUMBER,
            s._LOAD_BATCH_ID,
            s._INGESTED_AT,
            TRY_PARSE_JSON(s.RAW_LINE) AS p,
            SHA2(s.RAW_LINE, 256) AS payload_hash
        FROM OPS.STRM_RAW_PRODUCT_USAGE_EVENTS AS s
    ),

    checked AS (
        SELECT
            pr.*,
            ARRAY_CONSTRUCT_COMPACT(
                IFF(IS_OBJECT(pr.p), NULL, 'payload is not a JSON object'),
                IFF(IS_VARCHAR(pr.p:event_id) AND LENGTH(pr.p:event_id::VARCHAR) > 0, NULL,
                    'event_id missing or empty'),
                IFF(pr.p:event_name::VARCHAR IN (
                    'login', 'dashboard_viewed', 'report_created', 'export_run', 'api_call'
                ), NULL, 'unknown event_name'),
                IFF(OPS.UDF_PARSE_UTC_TS(pr.p:occurred_at::VARCHAR) IS NOT NULL, NULL,
                    'occurred_at is not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(OPS.UDF_PARSE_UTC_TS(pr.p:received_at::VARCHAR) IS NOT NULL, NULL,
                    'received_at is not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(IS_VARCHAR(pr.p:customer_id) AND LENGTH(pr.p:customer_id::VARCHAR) > 0, NULL,
                    'customer_id missing or empty'),
                IFF(IS_VARCHAR(pr.p:user_id) AND LENGTH(pr.p:user_id::VARCHAR) > 0, NULL,
                    'user_id missing or empty')
            ) AS violations
        FROM parsed AS pr
    ),

    classified AS (
        SELECT
            c.*,
            IFF(IS_OBJECT(c.p), c.p:event_id::VARCHAR, NULL) AS event_id,
            CASE
                WHEN c.p IS NULL THEN 'INVALID_JSON'
                WHEN ARRAY_SIZE(c.violations) > 0 THEN 'CONTRACT_VIOLATION'
            END AS error_code
        FROM checked AS c
    ),

    -- Rules 4 and 5 inside the batch: rank valid copies per EVENT_ID; a later copy whose hash
    -- differs from the first copy is a PAYLOAD_CONFLICT, so the outcome does not depend on
    -- how deliveries are split into batches.
    ranked AS (
        SELECT
            cl.*,
            ROW_NUMBER() OVER (
                PARTITION BY cl.error_code IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS copy_rank,
            FIRST_VALUE(cl.payload_hash) OVER (
                PARTITION BY cl.error_code IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS first_copy_hash,
            FIRST_VALUE(cl._SOURCE_FILE || ':' || cl._SOURCE_FILE_ROW_NUMBER) OVER (
                PARTITION BY cl.error_code IS NULL, cl.event_id
                ORDER BY cl._INGESTED_AT, cl._SOURCE_FILE, cl._SOURCE_FILE_ROW_NUMBER
            ) AS first_copy_location
        FROM classified AS cl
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
        CASE
            WHEN error_code IS NOT NULL THEN error_code
            WHEN copy_rank > 1 AND payload_hash <> first_copy_hash THEN 'PAYLOAD_CONFLICT'
        END,
        CASE
            WHEN error_code = 'INVALID_JSON' THEN 'TRY_PARSE_JSON returned NULL'
            WHEN error_code = 'CONTRACT_VIOLATION' THEN ARRAY_TO_STRING(violations, '; ')
            WHEN copy_rank > 1 AND payload_hash <> first_copy_hash
                THEN 'payload hash differs from first copy in this batch (' || first_copy_location || ')'
        END,
        IFF(error_code IS NULL, copy_rank, NULL)
    FROM ranked;

    UPDATE OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS AS b
    SET
        ERROR_CODE = 'PAYLOAD_CONFLICT',
        ERROR_DETAIL = 'payload hash differs from CLEAN row of cdc batch ' || c._CDC_BATCH_ID
        || ' (' || c._SOURCE_FILE || ')'
    FROM CLEAN.PRODUCT_USAGE_EVENTS AS c
    WHERE
        b._CDC_BATCH_ID = :cdc_batch_id
        AND b.ERROR_CODE IS NULL
        AND b.BATCH_COPY_RANK = 1
        AND c.EVENT_ID = b.EVENT_ID
        AND c.PAYLOAD_HASH <> b.PAYLOAD_HASH;

    INSERT INTO QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED (
        RAW_LINE, ERROR_CODE, ERROR_DETAIL, EVENT_ID, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER,
        _LOAD_BATCH_ID, _CDC_BATCH_ID, QUARANTINED_AT
    )
    SELECT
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
        AND b.ERROR_CODE IS NOT NULL
        AND NOT EXISTS (
            SELECT 1
            FROM QUARANTINE.PRODUCT_USAGE_EVENTS_REJECTED AS q
            WHERE
                q._LOAD_BATCH_ID = b._LOAD_BATCH_ID
                AND q._SOURCE_FILE = b._SOURCE_FILE
                AND q._SOURCE_FILE_ROW_NUMBER = b._SOURCE_FILE_ROW_NUMBER
                AND q.ERROR_CODE = b.ERROR_CODE
        );

    MERGE INTO CLEAN.PRODUCT_USAGE_EVENTS AS tgt
    USING (
        SELECT
            b.EVENT_ID,
            b.PAYLOAD:event_name::VARCHAR AS event_name,
            OPS.UDF_PARSE_UTC_TS(b.PAYLOAD:occurred_at::VARCHAR) AS occurred_at,
            OPS.UDF_PARSE_UTC_TS(b.PAYLOAD:received_at::VARCHAR) AS received_at,
            b.PAYLOAD:customer_id::VARCHAR AS customer_id,
            b.PAYLOAD:user_id::VARCHAR AS user_id,
            b.PAYLOAD,
            b.PAYLOAD_HASH,
            b._SOURCE_FILE,
            b._INGESTED_AT
        FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS AS b
        WHERE
            b._CDC_BATCH_ID = :cdc_batch_id
            AND b.ERROR_CODE IS NULL
            AND b.BATCH_COPY_RANK = 1
    ) AS src
        ON tgt.EVENT_ID = src.EVENT_ID
    WHEN NOT MATCHED THEN INSERT (
        EVENT_ID, EVENT_NAME, OCCURRED_AT, RECEIVED_AT, CUSTOMER_ID, USER_ID, PAYLOAD,
        PAYLOAD_HASH, _SOURCE_FILE, _INGESTED_AT, _CDC_BATCH_ID, _CDC_PROCESSED_AT
    ) VALUES (
        src.EVENT_ID, src.event_name, src.occurred_at, src.received_at, src.customer_id,
        src.user_id, src.PAYLOAD, src.PAYLOAD_HASH, src._SOURCE_FILE, src._INGESTED_AT,
        :cdc_batch_id, :processed_at
    );
    rows_inserted := SQLROWCOUNT;

    SELECT
        COUNT(*),
        COUNT_IF(ERROR_CODE IS NOT NULL)
    INTO :rows_read, :rows_quarantined
    FROM OPS.CDC_BUFFER_PRODUCT_USAGE_EVENTS
    WHERE _CDC_BATCH_ID = :cdc_batch_id;

    rows_duplicate := rows_read - rows_inserted - rows_quarantined;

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
