# Runbook: quarantine spike

**Detection:** `snowflake/monitoring/quarantine_growth.sql` flags `SPIKE` (daily quarantine rate
above 1 % and 3 times the trailing 7-day average), or unresolved `PAYLOAD_CONFLICT` rows older
than 2 days (docs/slo.md).

**Impact:** quarantined events are missing from CLEAN and the marts until replayed or resolved.
RAW keeps every line, so nothing is lost.

## Diagnose

1. Unresolved rows by `ERROR_CODE` and `ERROR_DETAIL`: second result of `quarantine_growth.sql`.
2. By cause:
   - `INVALID_JSON` concentrated in a few files: a producer bug or truncation; compare with the
     injected anomalies in spec 2.5;
   - `CONTRACT_VIOLATION` with one dominant detail: a contract change upstream (new event type,
     new currency, decimal amounts) or a too strict check;
   - `PAYLOAD_CONFLICT`: the same `event_id` re-sent with different content.
3. Check whether the local simulation quarantines the same lines (contract parity, see
   docs/ingestion-and-cdc.md).

## Fix

- Data was wrong: get corrected events from the source; mark the old lines `DISCARDED` with
  `snowflake/operations/resolve_quarantine.sql` (dry run first).
- Check was wrong or the contract legitimately changed: update the contract (spec, local
  contract, the CDC procedure in a new migration), deploy, then replay:
  `snow sql -f snowflake/operations/replay_quarantine.sql -D env=DEV -D source=billing -D error_code=CONTRACT_VIOLATION -D from_date=<d> -D to_date=<d> -D dry_run=TRUE`,
  review, repeat with `dry_run=FALSE`. Replay goes through RAW and the stream; lines that fail
  again are quarantined again under a `REPLAY-` batch.
- `PAYLOAD_CONFLICT`: never replayed (CLEAN keeps the first copy). Decide which version is
  right; keep the original (`KEPT_ORIGINAL`) or correct CLEAN through a documented manual fix.

## Verify

Rate back below target; `reconciliation_raw_clean.sql` shows no unexplained ids.
