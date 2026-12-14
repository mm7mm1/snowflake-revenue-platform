-- Shared SQL UDFs. Code objects are replaced on every deploy; they hold no state.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;

-- Strict parser for the contract's timestamp format (ISO-8601, UTC, Z suffix, seconds).
-- The Z is rewritten to an explicit offset so the result never depends on the session
-- TIMEZONE or TIMESTAMP_INPUT_FORMAT; REGEXP_LIKE is anchored to the whole string.
CREATE OR REPLACE FUNCTION OPS.UDF_PARSE_UTC_TS(TS_TEXT VARCHAR)
RETURNS TIMESTAMP_TZ
LANGUAGE SQL
IMMUTABLE
COMMENT = 'YYYY-MM-DDTHH:MI:SSZ -> TIMESTAMP_TZ (UTC); anything else -> NULL.'
AS
$$
    IFF(
        REGEXP_LIKE(TS_TEXT, '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'),
        TRY_TO_TIMESTAMP_TZ(REPLACE(TS_TEXT, 'Z', '+00:00'), 'YYYY-MM-DD"T"HH24:MI:SSTZH:TZM'),
        NULL
    )
$$;
