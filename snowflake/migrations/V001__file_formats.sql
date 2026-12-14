-- File formats. CREATE ... IF NOT EXISTS keeps re-runs side-effect free; a changed option
-- needs a new migration with ALTER FILE FORMAT so the change is reviewed and versioned.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- NDJSON loaded as one text column per line. TRY_PARSE_JSON is not available in COPY
-- transformations, so parsing happens in the CDC step and RAW never drops an invalid line.
-- Every CSV default that could alter the line is neutralised: no field delimiter, no quote
-- handling, no backslash escapes (JSON escapes must survive), no NULL substitution.
CREATE FILE FORMAT IF NOT EXISTS RAW.FF_JSONL_AS_TEXT
    TYPE = CSV
    FIELD_DELIMITER = NONE
    FIELD_OPTIONALLY_ENCLOSED_BY = NONE
    ESCAPE = NONE
    ESCAPE_UNENCLOSED_FIELD = NONE
    SKIP_HEADER = 0
    SKIP_BLANK_LINES = TRUE
    EMPTY_FIELD_AS_NULL = FALSE
    NULL_IF = ()
    TRIM_SPACE = FALSE
    ERROR_ON_COLUMN_COUNT_MISMATCH = FALSE
    REPLACE_INVALID_CHARACTERS = FALSE
    ENCODING = 'UTF8'
    COMPRESSION = AUTO
    COMMENT = 'JSON Lines as raw text: one VARCHAR per line, no parsing, no escaping.';

-- CRM export: header-driven load (MATCH_BY_COLUMN_NAME) so that schema evolution can add
-- the customer_tier column. ERROR_ON_COLUMN_COUNT_MISMATCH must be FALSE for that.
CREATE FILE FORMAT IF NOT EXISTS RAW.FF_CRM_CSV
    TYPE = CSV
    PARSE_HEADER = TRUE
    FIELD_DELIMITER = ','
    FIELD_OPTIONALLY_ENCLOSED_BY = '"'
    ESCAPE_UNENCLOSED_FIELD = NONE
    ERROR_ON_COLUMN_COUNT_MISMATCH = FALSE
    EMPTY_FIELD_AS_NULL = TRUE
    NULL_IF = ()
    TRIM_SPACE = FALSE
    SKIP_BLANK_LINES = TRUE
    REPLACE_INVALID_CHARACTERS = FALSE
    ENCODING = 'UTF8'
    COMPRESSION = AUTO
    COMMENT = 'CRM accounts CSV, RFC-4180, header parsed for MATCH_BY_COLUMN_NAME.';

-- FX rates: positional load with a transformation (needed for the METADATA$ columns).
-- A fifth column would be ignored rather than fail the file; the dbt source tests and the
-- drift check own that signal.
CREATE FILE FORMAT IF NOT EXISTS RAW.FF_FX_CSV
    TYPE = CSV
    SKIP_HEADER = 1
    FIELD_DELIMITER = ','
    FIELD_OPTIONALLY_ENCLOSED_BY = '"'
    ESCAPE_UNENCLOSED_FIELD = NONE
    ERROR_ON_COLUMN_COUNT_MISMATCH = FALSE
    EMPTY_FIELD_AS_NULL = TRUE
    NULL_IF = ()
    TRIM_SPACE = FALSE
    SKIP_BLANK_LINES = TRUE
    REPLACE_INVALID_CHARACTERS = FALSE
    ENCODING = 'UTF8'
    COMPRESSION = AUTO
    COMMENT = 'FX rates CSV: rate_date,currency,rate_to_usd,published_at.';
