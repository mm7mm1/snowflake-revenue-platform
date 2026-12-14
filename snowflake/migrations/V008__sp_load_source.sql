-- Bulk loading procedures (spec 3.7). Owner's rights: object names resolve in the database
-- the procedure lives in, so a cloned database (recovery lab) never writes to the original.
-- Tasks are owned by SRP_<ENV>_INGEST and call these procedures through USAGE on RAW_RW.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- OPS.SP_LOAD_SOURCE(source [, from_date, to_date, force_reload])
--   Scheduled mode (no dates): COPY over the whole source prefix; load metadata (64 days)
--   skips files already loaded, and the 90-day bucket lifecycle bounds the listing.
--   Range mode (dates set): only date=<delivery date> partitions in the range; files whose
--   load status is unknown (older than 64 days) are loaded with LOAD_UNCERTAIN_FILES, or
--   everything is reloaded with FORCE_RELOAD = TRUE. Duplicates in RAW are expected in that
--   case; the CDC MERGE on EVENT_ID keeps CLEAN unchanged.
-- Atomicity: COPY, the per-file audit and the final batch status commit together. A file
-- that fails to parse is skipped (ON_ERROR = SKIP_FILE) and makes the batch PARTIAL without
-- failing the task, so one corrupt file cannot suspend the pipeline. Any other error rolls
-- back, marks the batch FAILED and re-raises so the task run fails loudly.
CREATE OR REPLACE PROCEDURE OPS.SP_LOAD_SOURCE(
    SOURCE_NAME VARCHAR,
    FROM_DATE DATE DEFAULT NULL,
    TO_DATE DATE DEFAULT NULL,
    FORCE_RELOAD BOOLEAN DEFAULT FALSE
)
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'COPY INTO RAW for one source with batch and per-file audit. See V008 header.'
AS
$$
DECLARE
    src VARCHAR;
    batch_id VARCHAR;
    batch_started_at TIMESTAMP_TZ;
    target_table VARCHAR;
    stage_subpath VARCHAR;
    file_ext VARCHAR;
    file_pattern VARCHAR;
    date_alternation VARCHAR;
    copy_options VARCHAR;
    copy_sql VARCHAR;
    refresh_sql VARCHAR;
    content_key_sql VARCHAR;
    copy_query_id VARCHAR;
    files_loaded NUMBER DEFAULT 0;
    files_failed NUMBER DEFAULT 0;
    files_skipped NUMBER DEFAULT 0;
    rows_loaded NUMBER DEFAULT 0;
    batch_status VARCHAR;
    error_text VARCHAR;
    unknown_source EXCEPTION (-20101, 'SP_LOAD_SOURCE: SOURCE_NAME must be billing, usage, crm or fx.');
    invalid_date_range EXCEPTION (-20102, 'SP_LOAD_SOURCE: set both dates, FROM_DATE <= TO_DATE, span <= 92 days.');
BEGIN
    src := LOWER(TRIM(SOURCE_NAME));
    CASE (src)
        WHEN 'billing' THEN
            target_table := 'RAW.BILLING_EVENTS';
            stage_subpath := 'billing/events/';
            file_ext := 'jsonl';
        WHEN 'usage' THEN
            -- Fallback only: with Snowpipe enabled, bulk and pipe load metadata do not see each
            -- other, so using both would load every usage file twice.
            target_table := 'RAW.PRODUCT_USAGE_EVENTS';
            stage_subpath := 'product/usage/';
            file_ext := 'jsonl';
        WHEN 'crm' THEN
            target_table := 'RAW.CRM_ACCOUNTS';
            stage_subpath := 'crm/accounts/';
            file_ext := 'csv';
        WHEN 'fx' THEN
            target_table := 'RAW.FX_RATES';
            stage_subpath := 'fx/rates/';
            file_ext := 'csv';
        ELSE
            RAISE unknown_source;
    END CASE;

    IF (FROM_DATE IS NOT NULL OR TO_DATE IS NOT NULL) THEN
        IF (FROM_DATE IS NULL OR TO_DATE IS NULL) THEN
            RAISE invalid_date_range;
        END IF;
        IF (FROM_DATE > TO_DATE OR DATEDIFF(DAY, FROM_DATE, TO_DATE) > 91) THEN
            RAISE invalid_date_range;
        END IF;
        -- The date= partition is the delivery date, so a range selects deliveries, not
        -- business dates. Bulk PATTERN is matched against the full path.
        SELECT LISTAGG(TO_VARCHAR(DATEADD(DAY, g.day_offset, :FROM_DATE), 'YYYY-MM-DD'), '|')
                WITHIN GROUP (ORDER BY g.day_offset)
            INTO :date_alternation
            FROM (
                SELECT ROW_NUMBER() OVER (ORDER BY SEQ4()) - 1 AS day_offset
                FROM TABLE(GENERATOR(ROWCOUNT => 92))
            ) AS g
            WHERE g.day_offset <= DATEDIFF(DAY, :FROM_DATE, :TO_DATE);
        file_pattern := '.*/date=(' || date_alternation || ')/[^/]*[.]' || file_ext || '([.]gz)?';
        batch_id := 'BACKFILL-' || UUID_STRING();
    ELSE
        file_pattern := '.*[.]' || file_ext || '([.]gz)?';
        batch_id := UUID_STRING();
    END IF;

    copy_options := ' PATTERN = ''' || file_pattern || ''' ON_ERROR = SKIP_FILE'
        || CASE
            WHEN FORCE_RELOAD THEN ' FORCE = TRUE'
            WHEN date_alternation IS NOT NULL THEN ' LOAD_UNCERTAIN_FILES = TRUE'
            ELSE ''
        END;

    IF (src IN ('billing', 'usage')) THEN
        -- FILE_LAST_MODIFIED is TIMESTAMP_NTZ; it is pinned to UTC explicitly so the stored
        -- TIMESTAMP_TZ does not depend on the session TIMEZONE of whoever runs the load.
        copy_sql := 'COPY INTO ' || target_table
            || ' (RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _SOURCE_FILE_CONTENT_KEY,'
            || ' _SOURCE_FILE_LAST_MODIFIED, _LOAD_BATCH_ID, _INGESTED_AT)'
            || ' FROM (SELECT t.$1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, METADATA$FILE_CONTENT_KEY,'
            || ' TO_TIMESTAMP_TZ(TO_VARCHAR(METADATA$FILE_LAST_MODIFIED, ''YYYY-MM-DD HH24:MI:SS.FF9'')'
            || ' || '' +00:00'', ''YYYY-MM-DD HH24:MI:SS.FF9 TZH:TZM''),'
            || ' ''' || batch_id || ''', METADATA$START_SCAN_TIME'
            || ' FROM @RAW.LANDING_STAGE/' || stage_subpath || ' t)'
            || ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_JSONL_AS_TEXT'')'
            || copy_options;
    ELSEIF (src = 'crm') THEN
        -- No transformation allowed with MATCH_BY_COLUMN_NAME / schema evolution; metadata
        -- comes from INCLUDE_METADATA and the batch id is stamped after the COPY.
        copy_sql := 'COPY INTO RAW.CRM_ACCOUNTS FROM @RAW.LANDING_STAGE/' || stage_subpath
            || ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_CRM_CSV'')'
            || ' MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE'
            || ' INCLUDE_METADATA = (_SOURCE_FILE = METADATA$FILENAME,'
            || ' _SOURCE_FILE_ROW_NUMBER = METADATA$FILE_ROW_NUMBER, _INGESTED_AT = METADATA$START_SCAN_TIME)'
            || copy_options;
    ELSE
        copy_sql := 'COPY INTO RAW.FX_RATES (RATE_DATE, CURRENCY, RATE_TO_USD, PUBLISHED_AT,'
            || ' _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID, _INGESTED_AT)'
            || ' FROM (SELECT t.$1, t.$2, t.$3, t.$4, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER,'
            || ' ''' || batch_id || ''', METADATA$START_SCAN_TIME'
            || ' FROM @RAW.LANDING_STAGE/' || stage_subpath || ' t)'
            || ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_FX_CSV'')'
            || copy_options;
    END IF;

    batch_started_at := CURRENT_TIMESTAMP();
    INSERT INTO OPS.INGESTION_BATCHES (BATCH_ID, SOURCE, STARTED_AT, STATUS)
    VALUES (:batch_id, :src, :batch_started_at, 'RUNNING');

    -- DDL commits implicitly, so the directory refresh must run before the transaction.
    refresh_sql := 'ALTER STAGE RAW.LANDING_STAGE REFRESH SUBPATH = ''' || stage_subpath || '''';
    EXECUTE IMMEDIATE :refresh_sql;

    BEGIN TRANSACTION;

    EXECUTE IMMEDIATE :copy_sql;
    SELECT LAST_QUERY_ID() INTO :copy_query_id;

    IF (src = 'crm') THEN
        UPDATE RAW.CRM_ACCOUNTS SET _LOAD_BATCH_ID = :batch_id WHERE _LOAD_BATCH_ID IS NULL;
    END IF;

    -- COPY returns one row per attempted file, or a single "status" column when no file was
    -- processed. OBJECT_CONSTRUCT(*) reads both shapes without referencing absent columns.
    INSERT INTO OPS.FILE_LOAD_AUDIT (
        BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
        ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
    )
    WITH copy_result AS (
        SELECT OBJECT_CONSTRUCT(*) AS r
        FROM TABLE(RESULT_SCAN(:copy_query_id))
    ),

    attempted AS (
        SELECT
            GET_IGNORE_CASE(r, 'file')::VARCHAR AS full_name,
            UPPER(REPLACE(GET_IGNORE_CASE(r, 'status')::VARCHAR, ' ', '_')) AS copy_status,
            GET_IGNORE_CASE(r, 'rows_parsed')::NUMBER AS rows_parsed,
            GET_IGNORE_CASE(r, 'rows_loaded')::NUMBER AS rows_loaded,
            GET_IGNORE_CASE(r, 'first_error')::VARCHAR AS first_error
        FROM copy_result
        WHERE GET_IGNORE_CASE(r, 'file') IS NOT NULL
    )

    SELECT
        :batch_id,
        :src,
        SUBSTR(full_name, GREATEST(POSITION(:stage_subpath IN full_name), 1)),
        NULL,
        IFF(copy_status = 'LOAD_FAILED', 'LOAD_FAILED', 'LOADED'),
        rows_parsed,
        rows_loaded,
        first_error,
        CURRENT_TIMESTAMP()
    FROM attempted;

    IF (src IN ('billing', 'usage')) THEN
        content_key_sql := 'UPDATE OPS.FILE_LOAD_AUDIT AS a SET FILE_CONTENT_KEY = k.content_key'
            || ' FROM (SELECT _SOURCE_FILE, ANY_VALUE(_SOURCE_FILE_CONTENT_KEY) AS content_key'
            || ' FROM ' || target_table
            || ' WHERE _LOAD_BATCH_ID = ? AND _INGESTED_AT >= ? GROUP BY _SOURCE_FILE) AS k'
            || ' WHERE a.BATCH_ID = ? AND a.FILE_NAME = k._SOURCE_FILE';
        EXECUTE IMMEDIATE :content_key_sql USING (batch_id, batch_started_at, batch_id);
    END IF;

    -- Files that exist but were not attempted were skipped by load metadata. They are logged
    -- only when the object is newer than the last audit row for that path, i.e. once per
    -- re-delivery, instead of once per run for every historical file.
    INSERT INTO OPS.FILE_LOAD_AUDIT (
        BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
        ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
    )
    WITH listed AS (
        SELECT
            d.RELATIVE_PATH AS file_name,
            d.LAST_MODIFIED AS last_modified
        FROM DIRECTORY(@RAW.LANDING_STAGE) AS d
        WHERE STARTSWITH(d.RELATIVE_PATH, :stage_subpath)
            AND REGEXP_LIKE(d.RELATIVE_PATH, :file_pattern)
    ),

    previously_logged AS (
        SELECT
            FILE_NAME,
            MAX(LOGGED_AT) AS last_logged_at
        FROM OPS.FILE_LOAD_AUDIT
        WHERE SOURCE = :src AND BATCH_ID <> :batch_id
        GROUP BY FILE_NAME
    )

    SELECT
        :batch_id,
        :src,
        l.file_name,
        NULL,
        'SKIPPED_ALREADY_LOADED',
        0,
        0,
        NULL,
        CURRENT_TIMESTAMP()
    FROM listed AS l
    LEFT JOIN previously_logged AS p
        ON l.file_name = p.FILE_NAME
    WHERE
        NOT EXISTS (
            SELECT 1
            FROM OPS.FILE_LOAD_AUDIT AS a
            WHERE a.BATCH_ID = :batch_id AND a.FILE_NAME = l.file_name
        )
        AND (p.last_logged_at IS NULL OR l.last_modified > p.last_logged_at);

    SELECT
        COUNT_IF(STATUS = 'LOADED'),
        COUNT_IF(STATUS = 'LOAD_FAILED'),
        COUNT_IF(STATUS = 'SKIPPED_ALREADY_LOADED'),
        COALESCE(SUM(ROWS_LOADED), 0)
    INTO :files_loaded, :files_failed, :files_skipped, :rows_loaded
    FROM OPS.FILE_LOAD_AUDIT
    WHERE BATCH_ID = :batch_id;

    batch_status := IFF(files_failed > 0, 'PARTIAL', 'SUCCEEDED');

    UPDATE OPS.INGESTION_BATCHES
    SET
        FINISHED_AT = CURRENT_TIMESTAMP(),
        STATUS = :batch_status,
        FILES_SEEN = :files_loaded + :files_failed + :files_skipped,
        FILES_LOADED = :files_loaded,
        FILES_SKIPPED = :files_skipped,
        FILES_FAILED = :files_failed,
        ROWS_LOADED = :rows_loaded,
        ERROR_CLASS = IFF(:files_failed > 0, 'LOAD_FAILED', NULL),
        ERROR_MESSAGE = IFF(
            :files_failed > 0,
            :files_failed || ' file(s) failed to parse and were skipped; see OPS.FILE_LOAD_AUDIT.',
            NULL
        )
    WHERE BATCH_ID = :batch_id;

    COMMIT;

    RETURN OBJECT_CONSTRUCT(
        'batch_id', batch_id,
        'source', src,
        'status', batch_status,
        'files_loaded', files_loaded,
        'files_failed', files_failed,
        'files_skipped', files_skipped,
        'rows_loaded', rows_loaded
    );
EXCEPTION
    WHEN OTHER THEN
        error_text := SQLERRM;
        ROLLBACK;
        UPDATE OPS.INGESTION_BATCHES
        SET
            FINISHED_AT = CURRENT_TIMESTAMP(),
            STATUS = 'FAILED',
            ERROR_CLASS = 'LOAD_FAILED',
            ERROR_MESSAGE = LEFT(:error_text, 4000)
        WHERE BATCH_ID = :batch_id AND STATUS = 'RUNNING';
        RAISE;
END;
$$;

-- Daily reference load: CRM and FX are independent, so a failure in one must not prevent
-- the other. Both are attempted; the task fails afterwards if either failed (details are in
-- OPS.INGESTION_BATCHES, written by SP_LOAD_SOURCE before it re-raised).
CREATE OR REPLACE PROCEDURE OPS.SP_LOAD_REFERENCE_DAILY()
RETURNS VARIANT
LANGUAGE SQL
EXECUTE AS OWNER
COMMENT = 'Loads crm and fx; raises after both attempts if either failed.'
AS
$$
DECLARE
    crm_result VARIANT;
    fx_result VARIANT;
    crm_error VARCHAR;
    fx_error VARCHAR;
    reference_load_failed EXCEPTION (-20111, 'Reference load failed for crm and/or fx; see OPS.INGESTION_BATCHES.');
BEGIN
    BEGIN
        CALL OPS.SP_LOAD_SOURCE('crm') INTO :crm_result;
    EXCEPTION
        WHEN OTHER THEN
            crm_error := SQLERRM;
    END;
    BEGIN
        CALL OPS.SP_LOAD_SOURCE('fx') INTO :fx_result;
    EXCEPTION
        WHEN OTHER THEN
            fx_error := SQLERRM;
    END;
    IF (crm_error IS NOT NULL OR fx_error IS NOT NULL) THEN
        RAISE reference_load_failed;
    END IF;
    RETURN OBJECT_CONSTRUCT('crm', crm_result, 'fx', fx_result);
END;
$$;

GRANT USAGE ON PROCEDURE OPS.SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)
TO DATABASE ROLE SRP_<% env %>.RAW_RW;
GRANT USAGE ON PROCEDURE OPS.SP_LOAD_REFERENCE_DAILY() TO DATABASE ROLE SRP_<% env %>.RAW_RW;
