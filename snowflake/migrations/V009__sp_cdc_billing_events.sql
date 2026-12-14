-- RAW -> CLEAN CDC for billing events, implementing spec 3.2 rules 1-6.
--
-- One explicit transaction:
--   0. update the single row of OPS.CDC_LOCK_BILLING_EVENTS (serialises billing CDC and
--      retraction; makes _CDC_PROCESSED_AT monotonic across committed batches, which the dbt
--      incremental watermark relies on)
--   1. consume the append-only stream with one INSERT into the transient buffer; that INSERT
--      decides every row's outcome:
--   2. TRY_PARSE_JSON -> INVALID_JSON
--   3. contract gate (spec 3.2 table) -> CONTRACT_VIOLATION with every failed rule in ERROR_DETAIL
--   -  EVENT_ID listed in OPS.EVENT_RETRACTIONS -> RETRACTED (later copies of a retracted event)
--   4. rank copies per EVENT_ID by (_INGESTED_AT, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER)
--   5. the kept copy is the CLEAN row if the EVENT_ID is in CLEAN, else the first copy of the
--      batch; any copy whose hash differs from the kept copy -> PAYLOAD_CONFLICT, an identical
--      copy -> DUPLICATE, the first copy of an unseen EVENT_ID -> INSERT. The result does not
--      depend on how deliveries are split into batches.
--   quarantine insert idempotent on QUARANTINE_ID; insert-only MERGE on EVENT_ID
--   6. OPS.CDC_RUNS audit row after an independent reconciliation, buffer cleanup, COMMIT
-- On any error: ROLLBACK (the stream offset does not move, so a retry sees the same rows),
-- a FAILED audit row is written outside the transaction, and the error is re-raised.
-- The gate mirrors src/srp/local/contract.py rule for rule (the local gate also checks the
-- fields the staging models parse); ERROR_DETAIL wording differs.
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
    rows_to_insert NUMBER DEFAULT 0;
    rows_quarantined NUMBER DEFAULT 0;
    rows_duplicate NUMBER DEFAULT 0;
    error_text VARCHAR;
    cdc_identity_violation EXCEPTION (
        -20131, 'SP_CDC_BILLING_EVENTS: rows read <> inserted + duplicate + quarantined; rolled back.'
    );
BEGIN
    cdc_batch_id := UUID_STRING();
    run_started_at := CURRENT_TIMESTAMP();

    BEGIN TRANSACTION;

    UPDATE OPS.CDC_LOCK_BILLING_EVENTS
    SET LAST_LOCKED_AT = CURRENT_TIMESTAMP(), LAST_CDC_BATCH_ID = :cdc_batch_id;

    -- Taken after the lock: a waiting run therefore gets a later timestamp than the run it
    -- waited for.
    processed_at := CURRENT_TIMESTAMP();

    -- The only statement that reads the stream. Its offset advances at COMMIT.
    INSERT INTO OPS.CDC_BUFFER_BILLING_EVENTS (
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
        FROM OPS.STRM_RAW_BILLING_EVENTS AS s
    ),

    -- rule_entity selects the entity rules: the entity of a known event_type, and only when
    -- data.object is an object (otherwise that violation is reported and entity rules skipped).
    parsed AS (
        SELECT
            sr.*,
            IFF(IS_OBJECT(sr.p:data:object), sr.p:data:object, NULL) AS o,
            IFF(
                OPS.UDF_IS_IN(sr.p:event_type, ARRAY_CONSTRUCT(
                    'price.created', 'price.updated', 'customer.created', 'customer.updated',
                    'subscription.created', 'subscription.updated', 'subscription.canceled',
                    'invoice.finalized', 'invoice.paid', 'invoice.payment_failed', 'invoice.voided',
                    'invoice.marked_uncollectible', 'payment.succeeded', 'payment.failed',
                    'refund.created'
                )),
                SPLIT_PART(AS_VARCHAR(sr.p:event_type), '.', 1),
                NULL
            ) AS event_entity
        FROM stream_rows AS sr
    ),

    scoped AS (
        SELECT
            pr.*,
            IFF(pr.o IS NULL, '', COALESCE(pr.event_entity, '')) AS rule_entity,
            CASE IFF(pr.o IS NULL, '', COALESCE(pr.event_entity, ''))
                WHEN 'subscription' THEN pr.o:items
                WHEN 'invoice' THEN pr.o:lines
            END AS elements
        FROM parsed AS pr
    ),

    -- Per-element rules for subscription items and invoice lines. FLATTEN over NULL yields no
    -- rows, so absent or non-array element lists are reported by the row-level rules below.
    element_checks AS (
        SELECT
            sc.row_key,
            COUNT_IF(NOT IS_OBJECT(f.value)) AS non_objects,
            COUNT_IF(
                sc.rule_entity = 'subscription'
                AND NOT (
                    OPS.UDF_IS_STR(f.value:price_id)
                    AND OPS.UDF_IS_IN(f.value:billing_interval, ARRAY_CONSTRUCT('month', 'year'))
                    AND OPS.UDF_IS_INT(f.value:unit_amount, 0, NULL)
                    AND OPS.UDF_IS_INT(f.value:quantity, 1, NULL)
                )
            ) AS bad_items,
            COUNT(DISTINCT IFF(
                sc.rule_entity = 'subscription'
                AND OPS.UDF_IS_IN(f.value:billing_interval, ARRAY_CONSTRUCT('month', 'year')),
                AS_VARCHAR(f.value:billing_interval),
                NULL
            )) AS item_intervals,
            COUNT_IF(
                sc.rule_entity = 'invoice'
                AND NOT (
                    OPS.UDF_IS_INT(f.value:amount, NULL, NULL)
                    AND OPS.UDF_IS_INT(f.value:discount_amount, 0, NULL)
                    AND OPS.UDF_IS_TS(f.value:period_start)
                    AND OPS.UDF_IS_TS(f.value:period_end)
                    AND COALESCE(OPS.UDF_TS(f.value:period_start) <= OPS.UDF_TS(f.value:period_end), FALSE)
                    AND OPS.UDF_IS_STR(f.value:line_id)
                    AND OPS.UDF_IS_IN(f.value:line_type, ARRAY_CONSTRUCT('subscription', 'proration'))
                    AND OPS.UDF_IS_INT(f.value:quantity, 1, NULL)
                )
            ) AS bad_lines
        FROM scoped AS sc,
            LATERAL FLATTEN(INPUT => IFF(IS_ARRAY(sc.elements), sc.elements, NULL)) AS f
        GROUP BY sc.row_key
    ),

    -- IFF(<rule holds>, NULL, '<message>'); ARRAY_CONSTRUCT_COMPACT drops satisfied rules.
    -- Entity rules start with "rule_entity <> '<entity>' OR", so they pass for other entities.
    checked AS (
        SELECT
            sc.*,
            ARRAY_CONSTRUCT_COMPACT(
                -- envelope
                IFF(IS_OBJECT(sc.p), NULL, 'envelope is not a JSON object'),
                IFF(OPS.UDF_IS_STR(sc.p:event_id), NULL, 'event_id: missing or not a non-empty string'),
                IFF(OPS.UDF_IS_STR(sc.p:entity_id), NULL, 'entity_id: missing or not a non-empty string'),
                IFF(sc.event_entity IS NOT NULL, NULL, 'event_type: not one of the 15 known types'),
                IFF(
                    sc.event_entity IS NULL OR COALESCE(AS_VARCHAR(sc.p:entity_type) = sc.event_entity, FALSE),
                    NULL, 'entity_type: does not match event_type'
                ),
                IFF(OPS.UDF_IS_TS(sc.p:occurred_at), NULL, 'occurred_at: not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(OPS.UDF_IS_TS(sc.p:emitted_at), NULL, 'emitted_at: not YYYY-MM-DDTHH:MI:SSZ'),
                IFF(OPS.UDF_IS_INT(sc.p:entity_version, 1, NULL), NULL, 'entity_version: not an integer >= 1'),
                IFF(OPS.UDF_IS_INT(sc.p:schema_version, 1, 2), NULL, 'schema_version: not 1 or 2'),
                -- The key is required, its value may be JSON null: a missing key is SQL NULL.
                IFF(
                    COALESCE(IS_NULL_VALUE(sc.p:supersedes_event_id) OR IS_VARCHAR(sc.p:supersedes_event_id), FALSE),
                    NULL, 'supersedes_event_id: key missing or not null/string'
                ),
                IFF(sc.o IS NOT NULL, NULL, 'data.object: missing or not an object'),

                -- price
                IFF(sc.rule_entity <> 'price' OR OPS.UDF_IS_STR(sc.o:price_id), NULL, 'price_id: missing'),
                IFF(
                    sc.rule_entity <> 'price'
                    OR OPS.UDF_IS_IN(sc.o:plan_code, ARRAY_CONSTRUCT(
                        'starter', 'growth', 'scale', 'enterprise', 'premium_support'
                    )),
                    NULL, 'plan_code: not in the plan table'
                ),
                IFF(
                    sc.rule_entity <> 'price' OR OPS.UDF_IS_IN(sc.o:billing_interval, ARRAY_CONSTRUCT('month', 'year')),
                    NULL, 'billing_interval: not month or year'
                ),
                IFF(sc.rule_entity <> 'price' OR OPS.UDF_IS_INT(sc.o:unit_amount, 0, NULL), NULL,
                    'unit_amount: not an integer >= 0'),
                IFF(sc.rule_entity <> 'price' OR COALESCE(IS_BOOLEAN(sc.o:active), FALSE), NULL,
                    'active: not a boolean'),
                IFF(sc.rule_entity <> 'price' OR OPS.UDF_IS_INT(sc.o:plan_tier, NULL, NULL), NULL,
                    'plan_tier: not an integer'),
                IFF(sc.rule_entity <> 'price' OR OPS.UDF_IS_TS(sc.o:created_at), NULL, 'created_at: invalid'),

                -- currency is required on every entity
                IFF(
                    sc.rule_entity = '' OR OPS.UDF_IS_IN(sc.o:currency, ARRAY_CONSTRUCT('USD', 'EUR', 'GBP')),
                    NULL, 'currency: not USD, EUR or GBP'
                ),

                -- customer
                IFF(sc.rule_entity <> 'customer' OR OPS.UDF_IS_STR(sc.o:customer_id), NULL, 'customer_id: missing'),
                IFF(sc.rule_entity <> 'customer' OR OPS.UDF_IS_TS(sc.o:created_at), NULL, 'created_at: invalid'),

                -- subscription
                IFF(sc.rule_entity <> 'subscription' OR OPS.UDF_IS_STR(sc.o:subscription_id), NULL,
                    'subscription_id: missing'),
                IFF(sc.rule_entity <> 'subscription' OR OPS.UDF_IS_STR(sc.o:customer_id), NULL,
                    'customer_id: missing'),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR OPS.UDF_IS_IN(sc.o:status, ARRAY_CONSTRUCT('trialing', 'active', 'past_due', 'canceled')),
                    NULL, 'status: unknown subscription status'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR COALESCE(IS_ARRAY(sc.o:items) AND ARRAY_SIZE(sc.o:items) > 0, FALSE),
                    NULL, 'items: missing, not an array or empty'
                ),
                IFF(
                    sc.rule_entity NOT IN ('subscription', 'invoice') OR COALESCE(ec.non_objects, 0) = 0,
                    NULL, 'items/lines: every element must be an object'
                ),
                IFF(COALESCE(ec.bad_items, 0) = 0, NULL,
                    'items: price_id, billing_interval, unit_amount >= 0 or quantity >= 1 invalid'),
                IFF(COALESCE(ec.item_intervals, 0) <= 1, NULL, 'items: billing_interval differs between items'),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR OPS.UDF_IS_ABSENT(sc.o:discount)
                    OR COALESCE(IS_OBJECT(sc.o:discount), FALSE),
                    NULL, 'discount: not an object or null'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR NOT COALESCE(IS_OBJECT(sc.o:discount), FALSE)
                    OR (
                        OPS.UDF_IS_INT(sc.o:discount:percent_off, 1, 100)
                        AND OPS.UDF_IS_IN(sc.o:discount:duration, ARRAY_CONSTRUCT('forever', 'repeating'))
                        AND OPS.UDF_IS_TS(sc.o:discount:start)
                        AND (OPS.UDF_IS_ABSENT(sc.o:discount:end) OR OPS.UDF_IS_TS(sc.o:discount:end))
                        AND (
                            OPS.UDF_IS_ABSENT(sc.o:discount:duration_in_months)
                            OR OPS.UDF_IS_INT(sc.o:discount:duration_in_months, NULL, NULL)
                        )
                    ),
                    NULL, 'discount: percent_off 1..100, duration, start, end or duration_in_months invalid'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR NOT OPS.UDF_IS_TS(sc.o:discount:start)
                    OR NOT OPS.UDF_IS_TS(sc.o:discount:end)
                    OR COALESCE(OPS.UDF_TS(sc.o:discount:end) > OPS.UDF_TS(sc.o:discount:start), FALSE),
                    NULL, 'discount: end must be > start'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR OPS.UDF_IS_ABSENT(sc.o:cancellation_reason)
                    OR OPS.UDF_IS_IN(sc.o:cancellation_reason, ARRAY_CONSTRUCT(
                        'customer_request', 'payment_failed', 'trial_expired'
                    )),
                    NULL, 'cancellation_reason: unknown value'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR (OPS.UDF_IS_TS(sc.o:current_period_start) AND OPS.UDF_IS_TS(sc.o:current_period_end)),
                    NULL, 'current_period_start/end: invalid'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR NOT OPS.UDF_IS_TS(sc.o:current_period_start)
                    OR NOT OPS.UDF_IS_TS(sc.o:current_period_end)
                    OR COALESCE(OPS.UDF_TS(sc.o:current_period_start) < OPS.UDF_TS(sc.o:current_period_end), FALSE),
                    NULL, 'current_period_start must be < current_period_end'
                ),
                IFF(
                    sc.rule_entity <> 'subscription'
                    OR (
                        (OPS.UDF_IS_ABSENT(sc.o:trial_start) OR OPS.UDF_IS_TS(sc.o:trial_start))
                        AND (OPS.UDF_IS_ABSENT(sc.o:trial_end) OR OPS.UDF_IS_TS(sc.o:trial_end))
                        AND (OPS.UDF_IS_ABSENT(sc.o:canceled_at) OR OPS.UDF_IS_TS(sc.o:canceled_at))
                        AND (OPS.UDF_IS_ABSENT(sc.o:ended_at) OR OPS.UDF_IS_TS(sc.o:ended_at))
                        AND OPS.UDF_IS_TS(sc.o:start_date)
                        AND OPS.UDF_IS_TS(sc.o:created_at)
                    ),
                    NULL, 'trial/cancel/start/created timestamps: invalid'
                ),
                IFF(
                    sc.rule_entity <> 'subscription' OR COALESCE(IS_BOOLEAN(sc.o:cancel_at_period_end), FALSE),
                    NULL, 'cancel_at_period_end: not a boolean'
                ),

                -- invoice
                IFF(sc.rule_entity <> 'invoice' OR OPS.UDF_IS_STR(sc.o:invoice_id), NULL, 'invoice_id: missing'),
                IFF(sc.rule_entity <> 'invoice' OR OPS.UDF_IS_STR(sc.o:customer_id), NULL, 'customer_id: missing'),
                IFF(
                    sc.rule_entity <> 'invoice'
                    OR OPS.UDF_IS_IN(sc.o:status, ARRAY_CONSTRUCT('open', 'paid', 'void', 'uncollectible')),
                    NULL, 'status: unknown invoice status'
                ),
                IFF(sc.rule_entity <> 'invoice' OR COALESCE(IS_ARRAY(sc.o:lines), FALSE), NULL,
                    'lines: missing or not an array'),
                IFF(COALESCE(ec.bad_lines, 0) = 0, NULL,
                    'lines: amount, discount_amount >= 0, period, line_id, line_type or quantity >= 1 invalid'),
                IFF(
                    sc.rule_entity <> 'invoice'
                    OR (
                        OPS.UDF_IS_INT(sc.o:total, NULL, NULL)
                        AND OPS.UDF_IS_INT(sc.o:amount_paid, 0, NULL)
                        AND OPS.UDF_IS_INT(sc.o:subtotal, NULL, NULL)
                        AND OPS.UDF_IS_INT(sc.o:discount_total, NULL, NULL)
                        AND OPS.UDF_IS_INT(sc.o:amount_remaining, NULL, NULL)
                        AND OPS.UDF_IS_INT(sc.o:attempt_count, NULL, NULL)
                    ),
                    NULL, 'invoice amounts: not integers (amount_paid >= 0)'
                ),
                IFF(
                    sc.rule_entity <> 'invoice'
                    OR (
                        OPS.UDF_IS_TS(sc.o:invoice_date)
                        AND OPS.UDF_IS_TS(sc.o:due_date)
                        AND OPS.UDF_IS_TS(sc.o:period_start)
                        AND OPS.UDF_IS_TS(sc.o:period_end)
                        AND (OPS.UDF_IS_ABSENT(sc.o:next_payment_attempt) OR OPS.UDF_IS_TS(sc.o:next_payment_attempt))
                    ),
                    NULL, 'invoice timestamps: invalid'
                ),

                -- payment
                IFF(sc.rule_entity <> 'payment' OR OPS.UDF_IS_STR(sc.o:payment_id), NULL, 'payment_id: missing'),
                IFF(sc.rule_entity <> 'payment' OR OPS.UDF_IS_STR(sc.o:invoice_id), NULL, 'invoice_id: missing'),
                IFF(sc.rule_entity <> 'payment' OR OPS.UDF_IS_INT(sc.o:amount, 1, NULL), NULL,
                    'amount: not an integer > 0'),
                IFF(
                    sc.rule_entity <> 'payment' OR OPS.UDF_IS_IN(sc.o:status, ARRAY_CONSTRUCT('succeeded', 'failed')),
                    NULL, 'status: unknown payment status'
                ),
                IFF(sc.rule_entity <> 'payment' OR OPS.UDF_IS_INT(sc.o:attempt_number, 1, 4), NULL,
                    'attempt_number: not 1..4'),
                IFF(sc.rule_entity <> 'payment' OR OPS.UDF_IS_TS(sc.o:attempted_at), NULL, 'attempted_at: invalid'),

                -- refund
                IFF(sc.rule_entity <> 'refund' OR OPS.UDF_IS_STR(sc.o:refund_id), NULL, 'refund_id: missing'),
                IFF(sc.rule_entity <> 'refund' OR OPS.UDF_IS_STR(sc.o:payment_id), NULL, 'payment_id: missing'),
                IFF(sc.rule_entity <> 'refund' OR OPS.UDF_IS_INT(sc.o:amount, 1, NULL), NULL,
                    'amount: not an integer > 0'),
                IFF(sc.rule_entity <> 'refund' OR OPS.UDF_IS_TS(sc.o:refunded_at), NULL, 'refunded_at: invalid')
            ) AS violations
        FROM scoped AS sc
        LEFT JOIN element_checks AS ec
            ON sc.row_key = ec.row_key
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
        LEFT JOIN CLEAN.BILLING_EVENTS AS ce
            ON r.gate_error IS NULL AND r.event_id = ce.EVENT_ID
        LEFT JOIN OPS.EVENT_RETRACTIONS AS er
            ON r.gate_error IS NULL AND r.event_id = er.EVENT_ID AND er.SOURCE = 'billing_events'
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
    INSERT INTO QUARANTINE.BILLING_EVENTS_REJECTED (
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
    FROM OPS.CDC_BUFFER_BILLING_EVENTS AS b
    WHERE
        b._CDC_BATCH_ID = :cdc_batch_id
        AND b.CDC_OUTCOME = 'QUARANTINE'
        AND NOT EXISTS (
            SELECT 1
            FROM QUARANTINE.BILLING_EVENTS_REJECTED AS q
            WHERE q.QUARANTINE_ID = OPS.UDF_QUARANTINE_ID(
                b._LOAD_BATCH_ID, b._SOURCE_FILE, b._SOURCE_FILE_ROW_NUMBER, b.ERROR_CODE
            )
        )
    QUALIFY ROW_NUMBER() OVER (
        PARTITION BY b._LOAD_BATCH_ID, b._SOURCE_FILE, b._SOURCE_FILE_ROW_NUMBER, b.ERROR_CODE
        ORDER BY b._INGESTED_AT
    ) = 1;

    MERGE INTO CLEAN.BILLING_EVENTS AS tgt
    USING (
        SELECT
            b.EVENT_ID,
            AS_VARCHAR(b.PAYLOAD:event_type) AS event_type,
            AS_INTEGER(b.PAYLOAD:schema_version) AS schema_version,
            OPS.UDF_TS(b.PAYLOAD:occurred_at) AS occurred_at,
            OPS.UDF_TS(b.PAYLOAD:emitted_at) AS emitted_at,
            AS_VARCHAR(b.PAYLOAD:entity_type) AS entity_type,
            AS_VARCHAR(b.PAYLOAD:entity_id) AS entity_id,
            AS_INTEGER(b.PAYLOAD:entity_version) AS entity_version,
            AS_VARCHAR(b.PAYLOAD:supersedes_event_id) AS supersedes_event_id,
            b.PAYLOAD,
            b.PAYLOAD_HASH,
            b._SOURCE_FILE,
            b._SOURCE_FILE_ROW_NUMBER,
            b._INGESTED_AT,
            b._LOAD_BATCH_ID
        FROM OPS.CDC_BUFFER_BILLING_EVENTS AS b
        WHERE
            b._CDC_BATCH_ID = :cdc_batch_id
            AND b.CDC_OUTCOME = 'INSERT'
    ) AS src
        ON tgt.EVENT_ID = src.EVENT_ID
    WHEN NOT MATCHED THEN INSERT (
        EVENT_ID, EVENT_TYPE, SCHEMA_VERSION, OCCURRED_AT, EMITTED_AT, ENTITY_TYPE, ENTITY_ID,
        ENTITY_VERSION, SUPERSEDES_EVENT_ID, PAYLOAD, PAYLOAD_HASH, _SOURCE_FILE,
        _SOURCE_FILE_ROW_NUMBER, _INGESTED_AT, _CDC_BATCH_ID, _CDC_PROCESSED_AT, _LOAD_BATCH_ID
    ) VALUES (
        src.EVENT_ID, src.event_type, src.schema_version, src.occurred_at, src.emitted_at,
        src.entity_type, src.entity_id, src.entity_version, src.supersedes_event_id, src.PAYLOAD,
        src.PAYLOAD_HASH, src._SOURCE_FILE, src._SOURCE_FILE_ROW_NUMBER, src._INGESTED_AT,
        :cdc_batch_id, :processed_at, src._LOAD_BATCH_ID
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
    FROM OPS.CDC_BUFFER_BILLING_EVENTS
    WHERE _CDC_BATCH_ID = :cdc_batch_id;

    IF (rows_inserted <> rows_to_insert OR rows_read <> rows_inserted + rows_duplicate + rows_quarantined) THEN
        RAISE cdc_identity_violation;
    END IF;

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
