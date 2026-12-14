-- CRM schema drift (platform review H1). OPS.SP_LOAD_SOURCE adds every new CRM header column
-- before the COPY and raises if one is still missing, so MATCH_BY_COLUMN_NAME cannot drop a
-- column that is in the file. What it cannot see is a column that disappears from the files or
-- is renamed: MATCH_BY_COLUMN_NAME then loads NULL into the old column without an error. These
-- queries surface both directions. Expected result of queries 1 and 2: no rows.
-- Run: snow sql -f snowflake/monitoring/crm_schema_drift.sql -D env=DEV
-- https://docs.snowflake.com/en/sql-reference/sql/copy-into-table (MATCH_BY_COLUMN_NAME notes)
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;

-- 1. Columns of RAW.CRM_ACCOUNTS that are neither in the v1 table definition (V003) nor logged
--    by the load procedure: added outside the sanctioned path, so nobody reviewed them.
SELECT
    c.COLUMN_NAME,
    c.DATA_TYPE,
    c.ORDINAL_POSITION
FROM INFORMATION_SCHEMA.COLUMNS AS c
WHERE
    c.TABLE_SCHEMA = 'RAW'
    AND c.TABLE_NAME = 'CRM_ACCOUNTS'
    AND c.COLUMN_NAME NOT IN (
        'ACCOUNT_ID', 'ACCOUNT_NAME', 'BILLING_CUSTOMER_ID', 'SEGMENT', 'INDUSTRY', 'COUNTRY_CODE',
        'REGION', 'OWNER_EMAIL', 'EMPLOYEE_BAND', 'IS_DELETED', 'MODIFIED_AT', '_SOURCE_FILE',
        '_SOURCE_FILE_ROW_NUMBER', '_INGESTED_AT', '_LOAD_BATCH_ID'
    )
    AND c.COLUMN_NAME NOT IN (
        SELECT l.COLUMN_NAME
        FROM OPS.SCHEMA_EVOLUTION_LOG AS l
        WHERE l.TABLE_NAME = 'RAW.CRM_ACCOUNTS'
    )
ORDER BY c.ORDINAL_POSITION;

-- 2. Columns populated in the previous CRM batch and entirely NULL in the latest one: the
--    source stopped sending (or renamed) the column. OBJECT_CONSTRUCT(*) omits NULL values,
--    so a key that is absent from every row of a batch was NULL in all of them.
WITH batches AS (
    SELECT
        BATCH_ID,
        ROW_NUMBER() OVER (ORDER BY STARTED_AT DESC) AS recency
    FROM OPS.INGESTION_BATCHES
    WHERE SOURCE = 'crm' AND STATUS IN ('SUCCEEDED', 'PARTIAL') AND ROWS_LOADED > 0
    QUALIFY recency <= 2
),

crm_rows AS (
    SELECT *
    FROM RAW.CRM_ACCOUNTS
    WHERE _LOAD_BATCH_ID IN (SELECT b.BATCH_ID FROM batches AS b)
),

rows_as_objects AS (
    SELECT
        _LOAD_BATCH_ID AS load_batch_id,
        OBJECT_CONSTRUCT(*) AS r
    FROM crm_rows
),

populated AS (
    SELECT
        b.recency,
        f.key AS column_name,
        COUNT(*) AS non_null_values
    FROM rows_as_objects AS o
    INNER JOIN batches AS b
        ON o.load_batch_id = b.BATCH_ID,
        LATERAL FLATTEN(INPUT => o.r) AS f
    GROUP BY b.recency, f.key
)

SELECT
    prev.column_name,
    prev.non_null_values AS previous_batch_values,
    0 AS latest_batch_values
FROM populated AS prev
LEFT JOIN populated AS cur
    ON prev.column_name = cur.column_name AND cur.recency = 1
WHERE
    prev.recency = 2
    AND cur.column_name IS NULL
    AND NOT STARTSWITH(prev.column_name, '_')
ORDER BY prev.column_name;

-- 3. Columns added by managed schema evolution in the last 30 days (informational). The dbt
--    staging model selects explicit columns, so each new column needs a decision there.
SELECT
    TABLE_NAME,
    COLUMN_NAME,
    COLUMN_TYPE,
    SOURCE_FILE,
    LOAD_BATCH_ID,
    DETECTED_AT
FROM OPS.SCHEMA_EVOLUTION_LOG
WHERE DETECTED_AT >= DATEADD(DAY, -30, CURRENT_TIMESTAMP())
ORDER BY DETECTED_AT DESC;
