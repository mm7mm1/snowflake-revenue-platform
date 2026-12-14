-- RAW -> CLEAN CDC for billing events, implementing spec 3.2 rules 1-6.
--
-- One explicit transaction:
--   0. lock row in OPS.CDC_LOCKS (serialises concurrent callers; makes _CDC_PROCESSED_AT
--      monotonic across committed batches, which the dbt incremental watermark relies on)
--   1. consume the append-only stream with one INSERT into the transient buffer
--   2. TRY_PARSE_JSON -> INVALID_JSON
--   3. contract checks -> CONTRACT_VIOLATION with ERROR_DETAIL
--   4. rank copies per EVENT_ID by (_INGESTED_AT, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)
--   5. later copy in the batch with another hash than the first copy, or first copy whose
--      EVENT_ID exists in CLEAN with another hash -> PAYLOAD_CONFLICT; quarantine (idempotent);
--      insert-only MERGE on EVENT_ID
--   6. OPS.CDC_RUNS audit row, buffer cleanup, COMMIT
-- On any error: ROLLBACK (the stream offset does not move, so a retry sees the same rows),
-- a FAILED audit row is written outside the transaction, and the error is re-raised.
-- Identity recorded in OPS.CDC_RUNS: ROWS_READ = ROWS_INSERTED + ROWS_DUPLICATE + ROWS_QUARANTINED.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

CREATE OR REPLACE PROCEDURE OPS.SP_CDC_BILLING_EVENTS()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Stream -> CLEAN.BILLING_EVENTS + QUARANTINE, one transaction. See V009 header.'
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
    WHERE SOURCE = 'billing';

    -- Taken after the lock: a waiting run therefore gets a later timestamp than the run it
    -- waited for.
    processed_at := CURRENT_TIMESTAMP();

    -- The only statement that reads the stream. Its offset advances at COMMIT.
    INSERT INTO OPS.CDC_BUFFER_BILLING_EVENTS (
        _CDC_BATCH_ID, RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID,
        _INGESTED_AT, PAYLOAD, PAYLOAD_HASH, EVENT_ID, ERROR_CODE, ERROR_DETAIL, BATCH_COPY_RANK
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
        FROM OPS.STRM_RAW_BILLING_EVENTS AS s
    ),

    parsed AS (
        SELECT
            sr.*,
            -- Entity used to pick the amount rules: derived from event_type as the local
            -- contract does (src/srp/local/contract.py), envelope entity_type as fallback.
            COALESCE(
                IFF(IS_OBJECT(sr.p), NULLIF(SPLIT_PART(sr.p:event_type::VARCHAR, '.', 1), ''), NULL),
                IFF(IS_OBJECT(sr.p), sr.p:entity_type::VARCHAR, NULL),
                ''
            ) AS entity_type
        FROM stream_rows AS sr
    ),

    -- "Integer" means a JSON integer literal (TYPEOF = 'INTEGER') so that 4900.0 is rejected as in
    -- the local contract. PARSE_JSON is documented to keep 123.45 as DECIMAL; that it does the
    -- same for integral literals such as 4900.0 is assumed, not verified.
    -- Array rules: subscription items and invoice lines. FLATTEN without OUTER yields no
    -- rows for absent arrays; their absence is checked separately below.
    array_checks AS (
        SELECT
            pr.row_key,
            COUNT_IF(NOT COALESCE(
                TYPEOF(f.value:quantity) = 'INTEGER' AND f.value:quantity::NUMBER > 0, FALSE
            )) AS bad_quantities,
            COUNT_IF(NOT COALESCE(
                IFF(
                    pr.entity_type = 'subscription',
                    TYPEOF(f.value:unit_amount) = 'INTEGER',
                    TYPEOF(f.value:amount) = 'INTEGER' AND TYPEOF(f.value:discount_amount) = 'INTEGER'
                ),
                FALSE
            )) AS bad_amounts
        FROM parsed AS pr,
            LATERAL FLATTEN(
                INPUT => CASE pr.entity_type
                    WHEN 'subscription' THEN pr.p:data:object:items
                    WHEN 'invoice' THEN pr.p:data:object:lines
                END
            ) AS f
        WHERE IS_ARRAY(CASE pr.entity_type
            WHEN 'subscription' THEN pr.p:data:object:items
            WHEN 'invoice' THEN pr.p:data:object:lines
        END)
        GROUP BY pr.row_key
    ),

    -- IFF(<rule holds>, NULL, '<message>'): a NULL rule result (missing field) counts as a
    -- violation, and ARRAY_CONSTRUCT_COMPACT drops the NULLs of satisfied rules.
    checked AS (
        SELECT
            pr.*,
            ARRAY_CONSTRUCT_COMPACT(
                IFF(IS_OBJECT(pr.p), NULL, 'payload is not a JSON object'),
                IFF(IS_VARCHAR(pr.p:event_id) AND LENGTH(pr.p:event_id::VARCHAR) > 0, NULL,
                    'event_id missing or empty'),
                IFF(pr.p:event_type::VARCHAR IN (
                    'price.created', 'price.updated', 'customer.created', 'customer.updated',
                    'subscription.created', 'subscription.updated', 'subscription.canceled',
                    'invoice.finalized', 'invoice.paid', 'invoice.payment_failed', 'invoice.voided',
                    'invoice.marked_uncollectible', 'payment.succeeded', 'payment.failed',
                    'refund.created'
                ), NULL, 'unknown event_type'),
                IFF(IS_VARCHAR(pr.p:entity_type) AND LENGTH(pr.p:entity_type::VARCHAR) > 0, NULL,
                    'entity_type missing or empty'),
                IFF(IS_VARCHAR(pr.p:entity_id) AND LENGTH(pr.p:entity_id::VARCHAR) > 0, NULL,
                    'entity_id missing or empty'),
                IFF(TYPEOF(pr.p:schema_version) = 'INTEGER', NULL, 'schema_version must be an integer'),
                IFF(TYPEOF(pr.p:entity_version) = 'INTEGER', NULL, 'entity_version must be an integer'),
                IFF(OPS.UDF_PARSE_UTC_TS(pr.p:occurred_at::VARCHAR) IS NOT NULL, NULL,
                    'occurred_at is not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(OPS.UDF_PARSE_UTC_TS(pr.p:emitted_at::VARCHAR) IS NOT NULL, NULL,
                    'emitted_at is not YYYY-MM-DDTHH:MI:SSZ'),
                -- A missing key yields SQL NULL, so both tests are NULL and the rule fails:
                -- the key is required, its value may be JSON null.
                IFF(IS_NULL_VALUE(pr.p:supersedes_event_id) OR IS_VARCHAR(pr.p:supersedes_event_id), NULL,
                    'supersedes_event_id key missing or not null/string'),
                IFF(IS_OBJECT(pr.p:data:object), NULL, 'data.object missing or not an object'),
                IFF(pr.p:data:object:currency::VARCHAR IN ('USD', 'EUR', 'GBP'), NULL,
                    'currency not in USD, EUR, GBP'),
                IFF(pr.entity_type <> 'subscription' OR IS_ARRAY(pr.p:data:object:items), NULL,
                    'subscription items must be an array'),
                IFF(pr.entity_type <> 'invoice' OR IS_ARRAY(pr.p:data:object:lines), NULL,
                    'invoice lines must be an array'),
                IFF(COALESCE(ac.bad_quantities, 0) = 0, NULL, 'quantity must be a positive integer'),
                IFF(COALESCE(ac.bad_amounts, 0) = 0, NULL,
                    'item unit_amount or line amount/discount_amount not a valid integer'),
                IFF(pr.entity_type <> 'price' OR TYPEOF(pr.p:data:object:unit_amount) = 'INTEGER', NULL,
                    'price unit_amount must be an integer'),
                IFF(pr.entity_type <> 'invoice'
                    OR (TYPEOF(pr.p:data:object:subtotal) = 'INTEGER'
                        AND TYPEOF(pr.p:data:object:discount_total) = 'INTEGER'
                        AND TYPEOF(pr.p:data:object:total) = 'INTEGER'
                        AND TYPEOF(pr.p:data:object:amount_paid) = 'INTEGER'
                        AND TYPEOF(pr.p:data:object:amount_remaining) = 'INTEGER'), NULL,
                    'invoice amounts must be integers'),
                IFF(pr.entity_type <> 'payment' OR TYPEOF(pr.p:data:object:amount) = 'INTEGER', NULL,
                    'payment amount must be an integer'),
                IFF(pr.entity_type <> 'refund'
                    OR (TYPEOF(pr.p:data:object:amount) = 'INTEGER' AND pr.p:data:object:amount::NUMBER > 0), NULL,
                    'refund amount must be a positive integer')
            ) AS violations
        FROM parsed AS pr
        LEFT JOIN array_checks AS ac
            ON pr.row_key = ac.row_key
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

    -- Rule 5 against rows committed by earlier batches; runs before the MERGE.
    UPDATE OPS.CDC_BUFFER_BILLING_EVENTS AS b
    SET
        ERROR_CODE = 'PAYLOAD_CONFLICT',
        ERROR_DETAIL = 'payload hash differs from CLEAN row of cdc batch ' || c._CDC_BATCH_ID
        || ' (' || c._SOURCE_FILE || ':' || c._SOURCE_FILE_ROW_NUMBER || ')'
    FROM CLEAN.BILLING_EVENTS AS c
    WHERE
        b._CDC_BATCH_ID = :cdc_batch_id
        AND b.ERROR_CODE IS NULL
        AND b.BATCH_COPY_RANK = 1
        AND c.EVENT_ID = b.EVENT_ID
        AND c.PAYLOAD_HASH <> b.PAYLOAD_HASH;

    -- Idempotent: re-processing the same RAW row (stale stream recovery) adds nothing.
    INSERT INTO QUARANTINE.BILLING_EVENTS_REJECTED (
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
    FROM OPS.CDC_BUFFER_BILLING_EVENTS AS b
    WHERE
        b._CDC_BATCH_ID = :cdc_batch_id
        AND b.ERROR_CODE IS NOT NULL
        AND NOT EXISTS (
            SELECT 1
            FROM QUARANTINE.BILLING_EVENTS_REJECTED AS q
            WHERE
                q._LOAD_BATCH_ID = b._LOAD_BATCH_ID
                AND q._SOURCE_FILE = b._SOURCE_FILE
                AND q._SOURCE_FILE_ROW_NUMBER = b._SOURCE_FILE_ROW_NUMBER
                AND q.ERROR_CODE = b.ERROR_CODE
        );

    MERGE INTO CLEAN.BILLING_EVENTS AS tgt
    USING (
        SELECT
            b.EVENT_ID,
            b.PAYLOAD:event_type::VARCHAR AS event_type,
            b.PAYLOAD:schema_version::NUMBER AS schema_version,
            OPS.UDF_PARSE_UTC_TS(b.PAYLOAD:occurred_at::VARCHAR) AS occurred_at,
            OPS.UDF_PARSE_UTC_TS(b.PAYLOAD:emitted_at::VARCHAR) AS emitted_at,
            b.PAYLOAD:entity_type::VARCHAR AS entity_type,
            b.PAYLOAD:entity_id::VARCHAR AS entity_id,
            b.PAYLOAD:entity_version::NUMBER AS entity_version,
            b.PAYLOAD:supersedes_event_id::VARCHAR AS supersedes_event_id,
            b.PAYLOAD,
            b.PAYLOAD_HASH,
            b._SOURCE_FILE,
            b._SOURCE_FILE_ROW_NUMBER,
            b._INGESTED_AT
        FROM OPS.CDC_BUFFER_BILLING_EVENTS AS b
        WHERE
            b._CDC_BATCH_ID = :cdc_batch_id
            AND b.ERROR_CODE IS NULL
            AND b.BATCH_COPY_RANK = 1
    ) AS src
        ON tgt.EVENT_ID = src.EVENT_ID
    WHEN NOT MATCHED THEN INSERT (
        EVENT_ID, EVENT_TYPE, SCHEMA_VERSION, OCCURRED_AT, EMITTED_AT, ENTITY_TYPE, ENTITY_ID,
        ENTITY_VERSION, SUPERSEDES_EVENT_ID, PAYLOAD, PAYLOAD_HASH, _SOURCE_FILE,
        _SOURCE_FILE_ROW_NUMBER, _INGESTED_AT, _CDC_BATCH_ID, _CDC_PROCESSED_AT
    ) VALUES (
        src.EVENT_ID, src.event_type, src.schema_version, src.occurred_at, src.emitted_at,
        src.entity_type, src.entity_id, src.entity_version, src.supersedes_event_id, src.PAYLOAD,
        src.PAYLOAD_HASH, src._SOURCE_FILE, src._SOURCE_FILE_ROW_NUMBER, src._INGESTED_AT,
        :cdc_batch_id, :processed_at
    );
    rows_inserted := SQLROWCOUNT;

    SELECT
        COUNT(*),
        COUNT_IF(ERROR_CODE IS NOT NULL)
    INTO :rows_read, :rows_quarantined
    FROM OPS.CDC_BUFFER_BILLING_EVENTS
    WHERE _CDC_BATCH_ID = :cdc_batch_id;

    rows_duplicate := rows_read - rows_inserted - rows_quarantined;

    INSERT INTO OPS.CDC_RUNS (
        CDC_BATCH_ID, SOURCE, STARTED_AT, FINISHED_AT, ROWS_READ, ROWS_INSERTED,
        ROWS_DUPLICATE, ROWS_QUARANTINED, STATUS
    )
    VALUES (
        :cdc_batch_id, 'billing', :run_started_at, CURRENT_TIMESTAMP(), :rows_read,
        :rows_inserted, :rows_duplicate, :rows_quarantined, 'SUCCEEDED'
    );

    DELETE FROM OPS.CDC_BUFFER_BILLING_EVENTS WHERE _CDC_BATCH_ID = :cdc_batch_id;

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
        VALUES (:cdc_batch_id, 'billing', :run_started_at, CURRENT_TIMESTAMP(), 'FAILED', LEFT(:error_text, 4000));
        RAISE;
END;
$$;

GRANT USAGE ON PROCEDURE OPS.SP_CDC_BILLING_EVENTS() TO DATABASE ROLE SRP_<% env %>.RAW_RW;
