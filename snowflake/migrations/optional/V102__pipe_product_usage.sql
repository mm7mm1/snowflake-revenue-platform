-- OPTIONAL: Snowpipe auto-ingest for product usage (spec 3.7). Requires V101 and the Pub/Sub
-- IAM bindings. Without it, usage files are loaded with CALL OPS.SP_LOAD_SOURCE('usage');
-- never run both for the same files: bulk and pipe load metadata are independent, so each
-- file would land twice (CDC dedup keeps CLEAN correct, but RAW and cost double).
-- IF NOT EXISTS: replacing a pipe discards its 14-day load history.
-- A new pipe only sees notifications for files created after it exists; earlier files are
-- loaded with ALTER PIPE ... REFRESH (last 7 days only) or the bulk procedure.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- noqa: disable=LT02
CREATE PIPE IF NOT EXISTS RAW.PIPE_PRODUCT_USAGE
    AUTO_INGEST = TRUE
    INTEGRATION = 'SRP_<% env %>_GCS_NOTIFY_INT'
    COMMENT = 'Auto-ingest of landing/product/usage/ into RAW.PRODUCT_USAGE_EVENTS.'
-- noqa: enable=LT02
AS
COPY INTO RAW.PRODUCT_USAGE_EVENTS (
    RAW_LINE,
    _SOURCE_FILE,
    _SOURCE_FILE_ROW_NUMBER,
    _SOURCE_FILE_CONTENT_KEY,
    _SOURCE_FILE_LAST_MODIFIED,
    _LOAD_BATCH_ID,
    _INGESTED_AT
)
FROM (
    -- COPY maps SELECT items to the column list by position; aliases carry no meaning here.
    SELECT  -- noqa: AL03
        $1,
        METADATA$FILENAME,
        METADATA$FILE_ROW_NUMBER,
        METADATA$FILE_CONTENT_KEY,
        TO_TIMESTAMP_TZ(  -- noqa: AL03
            TO_VARCHAR(METADATA$FILE_LAST_MODIFIED, 'YYYY-MM-DD HH24:MI:SS.FF9') || ' +00:00',
            'YYYY-MM-DD HH24:MI:SS.FF9 TZH:TZM'
        ),
        'PIPE:' || METADATA$FILE_CONTENT_KEY,  -- noqa: AL03
        METADATA$START_SCAN_TIME
    FROM @RAW.LANDING_STAGE/product/usage/
)
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_JSONL_AS_TEXT')
PATTERN = '.*[.]jsonl([.]gz)?'
ON_ERROR = SKIP_FILE;
