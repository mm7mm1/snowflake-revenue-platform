# Failure scenarios

Each scenario lists the failure, the expected platform behaviour, where it is tested locally
(DuckDB simulation, `tests/e2e/test_e2e_pipeline.py`, marker `e2e`) and the Snowflake
counterpart, which is implemented but unverified until executed against an account
(see [cloud-execution-plan.md](cloud-execution-plan.md)).

| # | Failure | Expected behaviour | Local test | Snowflake counterpart / runbook |
|---|---------|--------------------|-----------|----------------------------------|
| 1 | Missing source data (a billing file never arrives) | marts diverge from truth; `dq_cash_reconciliation_monthly` / verify flag it; once the file arrives the next run converges | `test_missing_source_file_is_detected_and_recovers` | source freshness, `snowflake/monitoring/`; [runbooks/failed-load.md](runbooks/failed-load.md) |
| 2 | Duplicate billing events (same and other files, re-delivered content under a new name) | one row per `event_id` in CLEAN, metrics unchanged | `test_duplicate_billing_events_are_deduplicated` | insert-only MERGE in `OPS.SP_CDC_BILLING_EVENTS` |
| 3 | Corrupted input file (invalid encoding) | file marked `LOAD_FAILED`, other files load, batch `PARTIAL` | `test_corrupted_file_is_isolated` | `ON_ERROR = SKIP_FILE`, `OPS.FILE_LOAD_AUDIT`; [runbooks/corrupt-file.md](runbooks/corrupt-file.md) |
| 3b | Invalid JSON lines inside a valid file | lines quarantined as `INVALID_JSON`, rest of file processed | `test_invalid_json_lines_are_quarantined` | `TRY_PARSE_JSON` in CDC; [runbooks/quarantine-spike.md](runbooks/quarantine-spike.md) |
| 4 / 7 | Late subscription changes and incorrect historical updates (corrections) | history recomputed from the earliest changed `occurred_at`; superseded events excluded; equals full refresh and truth | `test_late_subscription_changes_and_corrections` | same dbt logic on Snowflake |
| 5 | Failed transformation | `dbt build` fails with `TRANSFORM_FAILED`; downstream marts are skipped and keep the last good content | `test_failed_transformation_keeps_downstream_marts`, `test_bad_fx_value_fails_transformation_and_keeps_marts` | [runbooks/failed-dbt-build.md](runbooks/failed-dbt-build.md) |
| 6 | Unexpected schema changes (v2 fields, new CSV column) | absorbed; CRM column added by schema evolution; drift reported as a warning | `test_unexpected_schema_changes_are_absorbed` | `ENABLE_SCHEMA_EVOLUTION`, `dq_schema_drift` |
| 8 | Interrupted incremental processing (crash inside CDC) | transaction rolls back rows and offset; retry yields the identical final state | `test_interrupted_incremental_processing_recovers` (+ unit tests with `SRP_CDC_FAIL_AT`) | stream offset only advances on commit |
| 9 | Failed deployment | stop on first failing step, restore with Time Travel clone or swap back | skipped locally (`test_failed_deployment_is_rolled_back` points to the runbook) | [runbooks/failed-deployment.md](runbooks/failed-deployment.md), [recovery.md](recovery.md) |
| 10 | Invalid business data (negative quantity, unknown currency) | quarantined as `CONTRACT_VIOLATION`, metrics unaffected | `test_invalid_business_data_is_quarantined` | contract checks in the CDC procedure |

Additional mechanisms covered by unit tests in `tests/unit/local/`: duplicate file name with
same content (skipped like COPY load metadata), changed content under the same name
(reloaded), stale-stream recovery and quarantine replay idempotency.

## Fault injection switches (local only)

| Variable | Effect |
|----------|--------|
| `SRP_LOAD_FAIL_AFTER_FILES=<n>` | loader raises after `n` files |
| `SRP_CDC_FAIL_AT=after_quarantine\|after_merge\|before_commit` | CDC raises inside the transaction |
| dbt var `simulate_failure_model=<model>` | the named model raises at run time |
