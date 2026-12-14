-- Performance experiments: capture metrics of the tagged benchmark queries into
-- OPS.PERF_BENCHMARK_RESULTS. Idempotent per query id.
-- Run: snow sql -f snowflake/performance/09_capture_results.sql -D env=DEV -D run_id=bench001
-- Uses INFORMATION_SCHEMA.QUERY_HISTORY_BY_USER (real time, last 7 days, this user's queries)
-- and GET_QUERY_OPERATOR_STATS (completed queries of the last 14 days). Run it as the same user
-- that ran the experiments, soon after them.
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_BENCH_XS_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:perf:capture';

INSERT INTO
    OPS.PERF_BENCHMARK_RESULTS (
        RUN_ID, EXPERIMENT, VARIANT, QUERY_ID, WAREHOUSE_NAME, WAREHOUSE_SIZE, START_TIME,
        TOTAL_ELAPSED_MS, COMPILATION_MS, EXECUTION_MS, QUEUED_MS, BYTES_SCANNED, PCT_SCANNED_FROM_CACHE,
        PARTITIONS_SCANNED, PARTITIONS_TOTAL, BYTES_SPILLED_LOCAL, BYTES_SPILLED_REMOTE, ROWS_PRODUCED
    )
SELECT
    SPLIT_PART(q.QUERY_TAG, ':', 4) AS run_id,
    SPLIT_PART(q.QUERY_TAG, ':', 5) AS experiment,
    SPLIT_PART(q.QUERY_TAG, ':', 6) AS variant,
    q.QUERY_ID,
    q.WAREHOUSE_NAME,
    q.WAREHOUSE_SIZE,
    q.START_TIME,
    q.TOTAL_ELAPSED_TIME,
    q.COMPILATION_TIME,
    q.EXECUTION_TIME,
    q.QUEUED_OVERLOAD_TIME + q.QUEUED_PROVISIONING_TIME AS queued_ms,
    q.BYTES_SCANNED,
    q.PERCENTAGE_SCANNED_FROM_CACHE,
    q.PARTITIONS_SCANNED,
    q.PARTITIONS_TOTAL,
    q.BYTES_SPILLED_TO_LOCAL_STORAGE,
    q.BYTES_SPILLED_TO_REMOTE_STORAGE,
    q.ROWS_PRODUCED
FROM
    TABLE(INFORMATION_SCHEMA.QUERY_HISTORY_BY_USER(
        USER_NAME => CURRENT_USER(),
        END_TIME_RANGE_START => DATEADD(DAY, -7, CURRENT_TIMESTAMP()),
        RESULT_LIMIT => 10000
    )) AS q
WHERE
    STARTSWITH(q.QUERY_TAG, 'srp:<% env %>:perf:<% run_id %>:')
    AND q.EXECUTION_STATUS = 'SUCCESS'
    AND q.QUERY_TYPE NOT IN ('ALTER_SESSION', 'USE')
    AND NOT EXISTS (
        SELECT 1
        FROM OPS.PERF_BENCHMARK_RESULTS AS r
        WHERE r.QUERY_ID = q.QUERY_ID
    );

-- Operator statistics per query (join fan-out, spilling operator, pruning per TableScan).
EXECUTE IMMEDIATE $$
DECLARE
    pending CURSOR FOR
        SELECT QUERY_ID
        FROM OPS.PERF_BENCHMARK_RESULTS
        WHERE RUN_ID = '<% run_id %>' AND OPERATOR_STATS IS NULL;
    qid VARCHAR;
    captured INTEGER DEFAULT 0;
BEGIN
    FOR p IN pending DO
        qid := p.QUERY_ID;
        BEGIN
            EXECUTE IMMEDIATE
                'UPDATE OPS.PERF_BENCHMARK_RESULTS SET OPERATOR_STATS = s.stats FROM ('
                || 'SELECT ARRAY_AGG(OBJECT_CONSTRUCT(''operator_id'', OPERATOR_ID, ''operator_type'', OPERATOR_TYPE, '
                || '''statistics'', OPERATOR_STATISTICS, ''time'', EXECUTION_TIME_BREAKDOWN)) '
                || 'WITHIN GROUP (ORDER BY OPERATOR_ID) AS stats '
                || 'FROM TABLE(GET_QUERY_OPERATOR_STATS(''' || qid || '''))) AS s '
                || 'WHERE QUERY_ID = ''' || qid || '''';
            captured := captured + 1;
        EXCEPTION
            WHEN OTHER THEN
                -- Result-cache hits have no operators; keep the row without statistics.
                NULL;
        END;
    END FOR;
    RETURN 'operator statistics captured for ' || captured || ' queries';
END;
$$;

SELECT
    EXPERIMENT,
    VARIANT,
    WAREHOUSE_SIZE,
    TOTAL_ELAPSED_MS,
    EXECUTION_MS,
    ROUND(BYTES_SCANNED / POWER(1024, 2), 1) AS mb_scanned,
    ROUND(PCT_SCANNED_FROM_CACHE, 3) AS pct_from_cache,
    PARTITIONS_SCANNED,
    PARTITIONS_TOTAL,
    ROUND(BYTES_SPILLED_LOCAL / POWER(1024, 2), 1) AS mb_spilled_local,
    ROUND(BYTES_SPILLED_REMOTE / POWER(1024, 2), 1) AS mb_spilled_remote,
    ROWS_PRODUCED
FROM OPS.PERF_BENCHMARK_RESULTS
WHERE RUN_ID = '<% run_id %>'
ORDER BY EXPERIMENT ASC, START_TIME ASC;
