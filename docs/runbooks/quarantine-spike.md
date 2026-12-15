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

- Data was wrong: get corrected events from the source, or submit corrected lines to
  `OPS.QUARANTINE_CORRECTIONS` and replay them (below); otherwise dismiss the records
  (`RESOLUTION = 'DISMISSED'`) with `snowflake/operations/resolve_quarantine.sql` (dry run
  first).
- Check was wrong or the contract legitimately changed: update the contract (spec, local
  contract, the CDC procedure in a new migration), deploy, then replay:
  `snow sql -f snowflake/operations/replay_quarantine.sql -D env=DEV -D source=billing -D error_code=CONTRACT_VIOLATION -D from_date=<d> -D to_date=<d> -D dry_run=TRUE`,
  review, repeat with `dry_run=FALSE`. The script submits the original lines as corrections
  and calls `OPS.SP_REPLAY_QUARANTINE`, which appends them to RAW as a `replay-<uuid>` batch
  with `_REPLAY_OF_QUARANTINE_ID`; the originals get `RESOLUTION = 'REPLAYED'`. Lines that fail
  again are quarantined again under the replay batch.
- `PAYLOAD_CONFLICT`: CLEAN keeps the first copy. If it is right, dismiss the conflict. If the
  later version is right and the CLEAN row is wrong, retract the CLEAN row
  (`snowflake/operations/retract_event.sql`, `OPS.SP_RETRACT_EVENT`) and get the event
  re-issued under a new `event_id` (later copies of a retracted `event_id` are quarantined as
  `RETRACTED`).

## Verify

Rate back below target; `reconciliation_raw_clean.sql` shows no unexplained ids.
