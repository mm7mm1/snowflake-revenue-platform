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

-- Contract gate predicates (spec 3.2 rule 3). Each returns TRUE or FALSE, never NULL, so a
-- missing field counts as a violation. AS_VARCHAR / AS_INTEGER return NULL for a VARIANT of
-- another type instead of raising, so no rule can fail the whole CDC batch with a cast error;
-- Snowflake does not promise short-circuit evaluation of AND, which rules out guarded casts.
-- https://docs.snowflake.com/en/sql-reference/functions/as_integer
CREATE OR REPLACE FUNCTION OPS.UDF_IS_STR(V VARIANT)
RETURNS BOOLEAN
LANGUAGE SQL
IMMUTABLE
COMMENT = 'Non-empty JSON string.'
AS
$$
    COALESCE(LENGTH(AS_VARCHAR(V)) > 0, FALSE)
$$;

-- "int" in the gate means a JSON integer literal: TYPEOF is INTEGER for 4900 and not for
-- 4900.0 (PARSE_JSON keeps a decimal point as DECIMAL; assumed for integral values, unverified).
CREATE OR REPLACE FUNCTION OPS.UDF_IS_INT(V VARIANT, LO NUMBER, HI NUMBER)
RETURNS BOOLEAN
LANGUAGE SQL
IMMUTABLE
COMMENT = 'JSON integer within [LO, HI]; NULL bounds are open.'
AS
$$
    COALESCE(
        TYPEOF(V) = 'INTEGER'
        AND AS_INTEGER(V) >= COALESCE(LO, AS_INTEGER(V))
        AND AS_INTEGER(V) <= COALESCE(HI, AS_INTEGER(V)),
        FALSE
    )
$$;

CREATE OR REPLACE FUNCTION OPS.UDF_IS_IN(V VARIANT, ALLOWED ARRAY)
RETURNS BOOLEAN
LANGUAGE SQL
IMMUTABLE
COMMENT = 'JSON string contained in ALLOWED.'
AS
$$
    COALESCE(ARRAY_CONTAINS(AS_VARCHAR(V)::VARIANT, ALLOWED), FALSE)
$$;

CREATE OR REPLACE FUNCTION OPS.UDF_TS(V VARIANT)
RETURNS TIMESTAMP_TZ
LANGUAGE SQL
IMMUTABLE
COMMENT = 'JSON string in the contract timestamp format -> TIMESTAMP_TZ; anything else -> NULL.'
AS
$$
    OPS.UDF_PARSE_UTC_TS(AS_VARCHAR(V))
$$;

CREATE OR REPLACE FUNCTION OPS.UDF_IS_TS(V VARIANT)
RETURNS BOOLEAN
LANGUAGE SQL
IMMUTABLE
COMMENT = 'JSON string in the contract timestamp format.'
AS
$$
    OPS.UDF_TS(V) IS NOT NULL
$$;

-- Absent means a missing key (SQL NULL) or JSON null; the gate treats both the same way.
CREATE OR REPLACE FUNCTION OPS.UDF_IS_ABSENT(V VARIANT)
RETURNS BOOLEAN
LANGUAGE SQL
IMMUTABLE
COMMENT = 'Missing key or JSON null.'
AS
$$
    V IS NULL OR IS_NULL_VALUE(V)
$$;

-- Idempotency key of a quarantine row (spec 3.2). Also inlined in V004 for the backfill.
CREATE OR REPLACE FUNCTION OPS.UDF_QUARANTINE_ID(
    LOAD_BATCH_ID VARCHAR, SOURCE_FILE VARCHAR, SOURCE_FILE_ROW_NUMBER NUMBER, ERROR_CODE VARCHAR
)
RETURNS VARCHAR
LANGUAGE SQL
IMMUTABLE
COMMENT = 'SHA2 of _LOAD_BATCH_ID|_SOURCE_FILE|_SOURCE_FILE_ROW_NUMBER|ERROR_CODE.'
AS
$$
    SHA2(LOAD_BATCH_ID || '|' || SOURCE_FILE || '|' || TO_VARCHAR(SOURCE_FILE_ROW_NUMBER) || '|' || ERROR_CODE, 256)
$$;
