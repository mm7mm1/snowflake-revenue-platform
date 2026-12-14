-- Bulk loading procedures (spec 3.7). Owner's rights: object names resolve in the database
-- the procedure lives in, so a cloned database (recovery lab) never writes to the original.
-- Tasks are owned by SRP_<ENV>_INGEST and call these procedures through USAGE on RAW_RW.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- OPS.SP_LOAD_SOURCE(source [, from_date, to_date, force_reload])
--
-- File selection. The stage directory table (LIST is not allowed in owner's rights Snowflake
-- Scripting) is refreshed and compared with OPS.FILE_LOAD_AUDIT:
--   scheduled mode (no dates): files with no audit row since their last modification, i.e. new
--     or re-delivered files. A file recorded as LOAD_FAILED stays excluded until it is
--     re-delivered or loaded with a date range, so one corrupt file is not retried every hour.
--   range mode (dates set): every file in the date=<delivery date> partitions of the range
--     (at most 92 days), with LOAD_UNCERTAIN_FILES (load metadata expires after 64 days) or
--     FORCE_RELOAD. Duplicates in RAW are expected then; the CDC MERGE keeps CLEAN unchanged.
-- Load metadata still decides what COPY skips; the explicit FILES lists only pin the set of
-- files so that a file arriving mid-run is neither loaded unaudited nor missed by INFER_SCHEMA.
--
-- File isolation without ON_ERROR = SKIP_FILE. Snowflake documents that ON_ERROR "might not
-- work as expected" for CSV loads into a table with a stream, and these JSON-as-text loads are
-- CSV loads into streamed tables. Each COPY therefore uses ON_ERROR = ABORT_STATEMENT: it loads
-- every file of its FILES list or none. When a chunk fails with a data error (SQLSTATE class
-- 22), each of its files is copied on its own; files that fail again are audited LOAD_FAILED
-- and the batch is PARTIAL. A failed statement inside an explicit transaction is rolled back on
-- its own and the transaction stays open, so the batch still commits as one unit. Any other
-- error (privileges, warehouse, timeout) rolls back, marks the batch FAILED and re-raises.
--
-- CRM managed schema evolution. ENABLE_SCHEMA_EVOLUTION does not apply to COPY run by a task,
-- so before the COPY the procedure reads the header of each selected file with INFER_SCHEMA,
-- adds every unseen column as VARCHAR, logs it in OPS.SCHEMA_EVOLUTION_LOG and verifies that
-- every header column exists. MATCH_BY_COLUMN_NAME therefore never meets a header column it
-- would have to drop. Header names must match [A-Z][A-Z0-9_]* (case-insensitive) because they
-- become identifiers; a file with another name, or an unreadable header, is LOAD_FAILED.
--
-- Docs: https://docs.snowflake.com/en/sql-reference/sql/copy-into-table (ON_ERROR, FILES,
-- MATCH_BY_COLUMN_NAME), https://docs.snowflake.com/en/user-guide/data-load-schema-evolution
-- ("isn't supported by tasks"), https://docs.snowflake.com/en/sql-reference/functions/infer_schema,
-- https://docs.snowflake.com/en/sql-reference/transactions (failed statements in a transaction).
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
    range_mode BOOLEAN DEFAULT FALSE;
    copy_head VARCHAR;
    copy_tail VARCHAR;
    copy_sql VARCHAR;
    refresh_sql VARCHAR;
    content_key_sql VARCHAR;
    copy_query_id VARCHAR;
    chunk_no NUMBER;
    file_list VARCHAR;
    single_file VARCHAR;
    loadable_files NUMBER DEFAULT 0;
    infer_sql VARCHAR;
    alter_sql VARCHAR;
    infer_query_id VARCHAR;
    bad_header_names VARCHAR;
    file_columns ARRAY;
    header_columns ARRAY;
    new_columns ARRAY;
    new_column_count NUMBER DEFAULT 0;
    new_column VARCHAR;
    new_column_file VARCHAR;
    file_error VARCHAR;
    still_missing NUMBER DEFAULT 0;
    files_loaded NUMBER DEFAULT 0;
    files_failed NUMBER DEFAULT 0;
    files_skipped NUMBER DEFAULT 0;
    rows_loaded NUMBER DEFAULT 0;
    batch_status VARCHAR;
    error_text VARCHAR;
    unknown_source EXCEPTION (-20101, 'SP_LOAD_SOURCE: SOURCE_NAME must be billing, usage, crm or fx.');
    invalid_date_range EXCEPTION (-20102, 'SP_LOAD_SOURCE: set both dates, FROM_DATE <= TO_DATE, span <= 92 days.');
    schema_evolution_failed EXCEPTION (-20103, 'SP_LOAD_SOURCE: a CRM header column is still missing from RAW.CRM_ACCOUNTS.');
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
        -- business dates. REGEXP_LIKE matches the whole relative path.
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
        range_mode := TRUE;
    ELSE
        file_pattern := '.*[.]' || file_ext || '([.]gz)?';
        batch_id := UUID_STRING();
    END IF;

    -- Statement pieces around the FILES list. Paths in FILES are relative to the stage URL.
    IF (src IN ('billing', 'usage')) THEN
        -- FILE_LAST_MODIFIED is TIMESTAMP_NTZ; it is pinned to UTC explicitly so the stored
        -- TIMESTAMP_TZ does not depend on the session TIMEZONE of whoever runs the load.
        copy_head := 'COPY INTO ' || target_table
            || ' (RAW_LINE, _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _SOURCE_FILE_CONTENT_KEY,'
            || ' _SOURCE_FILE_LAST_MODIFIED, _LOAD_BATCH_ID, _INGESTED_AT)'
            || ' FROM (SELECT t.$1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER, METADATA$FILE_CONTENT_KEY,'
            || ' TO_TIMESTAMP_TZ(TO_VARCHAR(METADATA$FILE_LAST_MODIFIED, ''YYYY-MM-DD HH24:MI:SS.FF9'')'
            || ' || '' +00:00'', ''YYYY-MM-DD HH24:MI:SS.FF9 TZH:TZM''),'
            || ' ''' || batch_id || ''', METADATA$START_SCAN_TIME'
            || ' FROM @RAW.LANDING_STAGE t)';
        copy_tail := ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_JSONL_AS_TEXT'')';
    ELSEIF (src = 'crm') THEN
        -- No transformation is allowed with MATCH_BY_COLUMN_NAME; metadata comes from
        -- INCLUDE_METADATA and the batch id is stamped after the COPY.
        copy_head := 'COPY INTO RAW.CRM_ACCOUNTS FROM @RAW.LANDING_STAGE';
        copy_tail := ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_CRM_CSV'')'
            || ' MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE'
            || ' INCLUDE_METADATA = (_SOURCE_FILE = METADATA$FILENAME,'
            || ' _SOURCE_FILE_ROW_NUMBER = METADATA$FILE_ROW_NUMBER, _INGESTED_AT = METADATA$START_SCAN_TIME)';
    ELSE
        copy_head := 'COPY INTO RAW.FX_RATES (RATE_DATE, CURRENCY, RATE_TO_USD, PUBLISHED_AT,'
            || ' _SOURCE_FILE, _SOURCE_FILE_ROW_NUMBER, _LOAD_BATCH_ID, _INGESTED_AT)'
            || ' FROM (SELECT t.$1, t.$2, t.$3, t.$4, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER,'
            || ' ''' || batch_id || ''', METADATA$START_SCAN_TIME'
            || ' FROM @RAW.LANDING_STAGE t)';
        copy_tail := ' FILE_FORMAT = (FORMAT_NAME = ''RAW.FF_FX_CSV'')';
    END IF;
    copy_tail := copy_tail || ' ON_ERROR = ABORT_STATEMENT'
        || CASE
            WHEN FORCE_RELOAD THEN ' FORCE = TRUE'
            WHEN range_mode THEN ' LOAD_UNCERTAIN_FILES = TRUE'
            ELSE ''
        END;

    batch_started_at := CURRENT_TIMESTAMP();
    INSERT INTO OPS.INGESTION_BATCHES (BATCH_ID, SOURCE, STARTED_AT, STATUS)
    VALUES (:batch_id, :src, :batch_started_at, 'RUNNING');

    -- DDL commits implicitly, so the directory refresh and the CRM column additions run before
    -- the load transaction.
    refresh_sql := 'ALTER STAGE RAW.LANDING_STAGE REFRESH SUBPATH = ''' || stage_subpath || '''';
    EXECUTE IMMEDIATE :refresh_sql;

    -- Working set of this run. A name outside [A-Za-z0-9=_./-] cannot be placed in a FILES list
    -- safely; such files are audited as LOAD_FAILED instead of being skipped silently.
    INSERT INTO OPS.LOAD_CANDIDATE_FILES (BATCH_ID, FILE_NAME, IS_LOADABLE, CHUNK_NO, RETRY_SINGLE)
    WITH listed AS (
        SELECT
            d.RELATIVE_PATH AS file_name,
            d.LAST_MODIFIED AS last_modified
        FROM DIRECTORY(@RAW.LANDING_STAGE) AS d
        WHERE
            STARTSWITH(d.RELATIVE_PATH, :stage_subpath)
            AND REGEXP_LIKE(d.RELATIVE_PATH, :file_pattern)
    ),

    last_audit AS (
        SELECT
            FILE_NAME,
            MAX(LOGGED_AT) AS last_logged_at
        FROM OPS.FILE_LOAD_AUDIT
        WHERE SOURCE = :src
        GROUP BY FILE_NAME
    ),

    eligible AS (
        SELECT
            l.file_name,
            REGEXP_LIKE(l.file_name, '[A-Za-z0-9=_./-]+') AS is_loadable
        FROM listed AS l
        LEFT JOIN last_audit AS a
            ON l.file_name = a.FILE_NAME
        WHERE
            :range_mode
            OR a.last_logged_at IS NULL
            OR l.last_modified > a.last_logged_at
    )

    SELECT
        :batch_id,
        file_name,
        is_loadable,
        IFF(
            is_loadable,
            FLOOR((ROW_NUMBER() OVER (PARTITION BY is_loadable ORDER BY file_name) - 1) / 1000),
            NULL
        ),
        FALSE
    FROM eligible;

    SELECT COUNT_IF(IS_LOADABLE)
    INTO :loadable_files
    FROM OPS.LOAD_CANDIDATE_FILES
    WHERE BATCH_ID = :batch_id;

    IF (src = 'crm' AND loadable_files > 0) THEN
        -- Headers are read file by file so that one unreadable file is isolated (LOAD_FAILED)
        -- instead of blocking every later CRM delivery. IGNORE_CASE returns upper-case names,
        -- the form MATCH_BY_COLUMN_NAME = CASE_INSENSITIVE and INFORMATION_SCHEMA use.
        header_columns := ARRAY_CONSTRUCT();
        LET crm_rs RESULTSET := (
            SELECT FILE_NAME
            FROM OPS.LOAD_CANDIDATE_FILES
            WHERE BATCH_ID = :batch_id AND IS_LOADABLE
            ORDER BY FILE_NAME
        );
        LET crm_cursor CURSOR FOR crm_rs;
        FOR crm_file IN crm_cursor DO
            single_file := crm_file.FILE_NAME;
            BEGIN
                infer_sql := 'SELECT COLUMN_NAME FROM TABLE(INFER_SCHEMA('
                    || 'LOCATION => ''@RAW.LANDING_STAGE'', FILE_FORMAT => ''RAW.FF_CRM_CSV'','
                    || ' IGNORE_CASE => TRUE, FILES => (''' || single_file || ''')))';
                EXECUTE IMMEDIATE :infer_sql;
                infer_query_id := LAST_QUERY_ID();
                SELECT
                    ARRAY_AGG(COLUMN_NAME) WITHIN GROUP (ORDER BY COLUMN_NAME),
                    LISTAGG(IFF(REGEXP_LIKE(COLUMN_NAME, '[A-Z][A-Z0-9_]{0,250}'), NULL, COLUMN_NAME), ', ')
                INTO :file_columns, :bad_header_names
                FROM TABLE(RESULT_SCAN(:infer_query_id));
                IF (COALESCE(bad_header_names, '') = '') THEN
                    header_columns := ARRAY_CAT(
                        header_columns,
                        ARRAY_CONSTRUCT(OBJECT_CONSTRUCT('file', single_file, 'columns', file_columns))
                    );
                ELSE
                    -- Header names become identifiers; anything else is a delivery defect.
                    UPDATE OPS.LOAD_CANDIDATE_FILES
                    SET
                        IS_LOADABLE = FALSE,
                        CHUNK_NO = NULL,
                        SKIP_REASON = LEFT('unsupported CRM header column name(s): ' || :bad_header_names, 4000)
                    WHERE BATCH_ID = :batch_id AND FILE_NAME = :single_file;
                END IF;
            EXCEPTION
                WHEN OTHER THEN
                    IF (NOT STARTSWITH(COALESCE(SQLSTATE, ''), '22')) THEN
                        RAISE;
                    END IF;
                    file_error := SQLERRM;
                    UPDATE OPS.LOAD_CANDIDATE_FILES
                    SET
                        IS_LOADABLE = FALSE,
                        CHUNK_NO = NULL,
                        SKIP_REASON = LEFT('CRM header could not be read: ' || :file_error, 4000)
                    WHERE BATCH_ID = :batch_id AND FILE_NAME = :single_file;
            END;
        END FOR;

        -- Unseen header columns, each with the first file that carried it.
        SELECT ARRAY_AGG(OBJECT_CONSTRUCT('column_name', h.column_name, 'source_file', h.source_file))
            WITHIN GROUP (ORDER BY h.column_name)
        INTO :new_columns
        FROM (
            SELECT
                c.value::VARCHAR AS column_name,
                MIN(f.value:file::VARCHAR) AS source_file
            FROM TABLE(FLATTEN(INPUT => :header_columns)) AS f,
                LATERAL FLATTEN(INPUT => f.value:columns) AS c
            GROUP BY c.value::VARCHAR
        ) AS h
        WHERE h.column_name NOT IN (
            SELECT COLUMN_NAME
            FROM INFORMATION_SCHEMA.COLUMNS
            WHERE TABLE_SCHEMA = 'RAW' AND TABLE_NAME = 'CRM_ACCOUNTS'
        );

        new_column_count := COALESCE(ARRAY_SIZE(new_columns), 0);
        IF (new_column_count > 0) THEN
            FOR col_idx IN 1 TO new_column_count DO
                new_column := GET(GET(new_columns, col_idx - 1), 'column_name')::VARCHAR;
                new_column_file := GET(GET(new_columns, col_idx - 1), 'source_file')::VARCHAR;
                alter_sql := 'ALTER TABLE RAW.CRM_ACCOUNTS ADD COLUMN IF NOT EXISTS ' || new_column || ' VARCHAR';
                EXECUTE IMMEDIATE :alter_sql;
                INSERT INTO OPS.SCHEMA_EVOLUTION_LOG (
                    TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, SOURCE_FILE, LOAD_BATCH_ID, DETECTED_AT
                )
                VALUES ('RAW.CRM_ACCOUNTS', :new_column, 'VARCHAR', :new_column_file, :batch_id, CURRENT_TIMESTAMP());
            END FOR;
        END IF;

        -- Post-condition: MATCH_BY_COLUMN_NAME can no longer meet a header column it would drop.
        SELECT COUNT(DISTINCT c.value::VARCHAR)
        INTO :still_missing
        FROM TABLE(FLATTEN(INPUT => :header_columns)) AS f,
            LATERAL FLATTEN(INPUT => f.value:columns) AS c
        WHERE c.value::VARCHAR NOT IN (
            SELECT COLUMN_NAME
            FROM INFORMATION_SCHEMA.COLUMNS
            WHERE TABLE_SCHEMA = 'RAW' AND TABLE_NAME = 'CRM_ACCOUNTS'
        );
        IF (still_missing > 0) THEN
            RAISE schema_evolution_failed;
        END IF;
    END IF;

    BEGIN TRANSACTION;

    -- Pass 1: one COPY per chunk of up to 1000 files.
    LET chunk_rs RESULTSET := (
        SELECT
            CHUNK_NO,
            LISTAGG('''' || FILE_NAME || '''', ', ') WITHIN GROUP (ORDER BY FILE_NAME) AS file_list
        FROM OPS.LOAD_CANDIDATE_FILES
        WHERE BATCH_ID = :batch_id AND IS_LOADABLE
        GROUP BY CHUNK_NO
        ORDER BY CHUNK_NO
    );
    LET chunk_cursor CURSOR FOR chunk_rs;
    FOR chunk IN chunk_cursor DO
        chunk_no := chunk.CHUNK_NO;
        file_list := chunk.FILE_LIST;
        BEGIN
            copy_sql := copy_head || ' FILES = (' || file_list || ')' || copy_tail;
            EXECUTE IMMEDIATE :copy_sql;
            copy_query_id := LAST_QUERY_ID();
            -- COPY returns one row per attempted file, or a single "status" column when no file
            -- was processed. OBJECT_CONSTRUCT(*) reads both shapes without naming absent columns.
            INSERT INTO OPS.FILE_LOAD_AUDIT (
                BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
                ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
            )
            WITH copy_result AS (
                SELECT OBJECT_CONSTRUCT(*) AS r
                FROM TABLE(RESULT_SCAN(:copy_query_id))
            )

            SELECT
                :batch_id,
                :src,
                SUBSTR(
                    GET_IGNORE_CASE(r, 'file')::VARCHAR,
                    GREATEST(POSITION(:stage_subpath, GET_IGNORE_CASE(r, 'file')::VARCHAR), 1)
                ),
                NULL,
                IFF(UPPER(GET_IGNORE_CASE(r, 'status')::VARCHAR) = 'LOADED', 'LOADED', 'LOAD_FAILED'),
                GET_IGNORE_CASE(r, 'rows_parsed')::NUMBER,
                GET_IGNORE_CASE(r, 'rows_loaded')::NUMBER,
                GET_IGNORE_CASE(r, 'first_error')::VARCHAR,
                CURRENT_TIMESTAMP()
            FROM copy_result
            WHERE GET_IGNORE_CASE(r, 'file') IS NOT NULL;
        EXCEPTION
            WHEN OTHER THEN
                -- Only data errors are isolated per file; anything systemic fails the batch.
                IF (NOT STARTSWITH(COALESCE(SQLSTATE, ''), '22')) THEN
                    RAISE;
                END IF;
                UPDATE OPS.LOAD_CANDIDATE_FILES
                SET RETRY_SINGLE = TRUE
                WHERE BATCH_ID = :batch_id AND CHUNK_NO = :chunk_no;
        END;
    END FOR;

    -- Pass 2: files of failed chunks, one COPY each.
    LET single_rs RESULTSET := (
        SELECT FILE_NAME
        FROM OPS.LOAD_CANDIDATE_FILES
        WHERE BATCH_ID = :batch_id AND RETRY_SINGLE
        ORDER BY FILE_NAME
    );
    LET single_cursor CURSOR FOR single_rs;
    FOR f IN single_cursor DO
        single_file := f.FILE_NAME;
        BEGIN
            copy_sql := copy_head || ' FILES = (''' || single_file || ''')' || copy_tail;
            EXECUTE IMMEDIATE :copy_sql;
            copy_query_id := LAST_QUERY_ID();
            INSERT INTO OPS.FILE_LOAD_AUDIT (
                BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
                ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
            )
            WITH copy_result AS (
                SELECT OBJECT_CONSTRUCT(*) AS r
                FROM TABLE(RESULT_SCAN(:copy_query_id))
            )

            SELECT
                :batch_id,
                :src,
                :single_file,
                NULL,
                IFF(UPPER(GET_IGNORE_CASE(r, 'status')::VARCHAR) = 'LOADED', 'LOADED', 'LOAD_FAILED'),
                GET_IGNORE_CASE(r, 'rows_parsed')::NUMBER,
                GET_IGNORE_CASE(r, 'rows_loaded')::NUMBER,
                GET_IGNORE_CASE(r, 'first_error')::VARCHAR,
                CURRENT_TIMESTAMP()
            FROM copy_result
            WHERE GET_IGNORE_CASE(r, 'file') IS NOT NULL;
        EXCEPTION
            WHEN OTHER THEN
                IF (NOT STARTSWITH(COALESCE(SQLSTATE, ''), '22')) THEN
                    RAISE;
                END IF;
                file_error := SQLERRM;
                INSERT INTO OPS.FILE_LOAD_AUDIT (
                    BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
                    ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
                )
                VALUES (
                    :batch_id, :src, :single_file, NULL, 'LOAD_FAILED', NULL, 0,
                    LEFT(:file_error, 4000), CURRENT_TIMESTAMP()
                );
        END;
    END FOR;

    IF (src = 'crm') THEN
        UPDATE RAW.CRM_ACCOUNTS SET _LOAD_BATCH_ID = :batch_id WHERE _LOAD_BATCH_ID IS NULL;
    END IF;

    IF (src IN ('billing', 'usage')) THEN
        content_key_sql := 'UPDATE OPS.FILE_LOAD_AUDIT AS a SET FILE_CONTENT_KEY = k.content_key'
            || ' FROM (SELECT _SOURCE_FILE, ANY_VALUE(_SOURCE_FILE_CONTENT_KEY) AS content_key'
            || ' FROM ' || target_table
            || ' WHERE _LOAD_BATCH_ID = ? AND _INGESTED_AT >= ? GROUP BY _SOURCE_FILE) AS k'
            || ' WHERE a.BATCH_ID = ? AND a.FILE_NAME = k._SOURCE_FILE';
        EXECUTE IMMEDIATE :content_key_sql USING (batch_id, batch_started_at, batch_id);
    END IF;

    -- Selected files that COPY did not attempt were skipped by its load metadata; non-loadable
    -- files (unsafe name, unreadable or invalid CRM header) need a re-delivery.
    INSERT INTO OPS.FILE_LOAD_AUDIT (
        BATCH_ID, SOURCE, FILE_NAME, FILE_CONTENT_KEY, STATUS,
        ROWS_PARSED, ROWS_LOADED, FIRST_ERROR, LOGGED_AT
    )
    SELECT
        :batch_id,
        :src,
        c.FILE_NAME,
        NULL,
        IFF(c.IS_LOADABLE, 'SKIPPED_ALREADY_LOADED', 'LOAD_FAILED'),
        0,
        0,
        IFF(
            c.IS_LOADABLE,
            NULL,
            COALESCE(c.SKIP_REASON, 'file name has characters outside [A-Za-z0-9=_./-]; not loaded')
        ),
        CURRENT_TIMESTAMP()
    FROM OPS.LOAD_CANDIDATE_FILES AS c
    WHERE
        c.BATCH_ID = :batch_id
        AND NOT EXISTS (
            SELECT 1
            FROM OPS.FILE_LOAD_AUDIT AS a
            WHERE a.BATCH_ID = :batch_id AND a.FILE_NAME = c.FILE_NAME
        );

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
            :files_failed || ' file(s) failed and were not loaded; see OPS.FILE_LOAD_AUDIT.',
            NULL
        )
    WHERE BATCH_ID = :batch_id;

    DELETE FROM OPS.LOAD_CANDIDATE_FILES WHERE BATCH_ID = :batch_id;

    COMMIT;

    RETURN OBJECT_CONSTRUCT(
        'batch_id', batch_id,
        'source', src,
        'status', batch_status,
        'files_loaded', files_loaded,
        'files_failed', files_failed,
        'files_skipped', files_skipped,
        'rows_loaded', rows_loaded,
        'columns_added', COALESCE(ARRAY_SIZE(new_columns), 0)
    );
EXCEPTION
    WHEN OTHER THEN
        error_text := SQLERRM;
        ROLLBACK;
        DELETE FROM OPS.LOAD_CANDIDATE_FILES WHERE BATCH_ID = :batch_id;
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
