-- Retract one CLEAN event that passed the contract gate but is wrong and will not be corrected
-- by the provider (spec 3.2). Moves the CLEAN row to quarantine as RETRACTED (resolved as
-- DISMISSED), logs it in OPS.EVENT_RETRACTIONS and deletes it from CLEAN, in one transaction
-- under the CDC lock. Later copies of the event are quarantined as RETRACTED.
-- Run: snow sql -f snowflake/operations/retract_event.sql -D env=DEV -D source=billing
--        -D event_id=evt_example_0001 -D "reason=duplicate charge confirmed by finance"
-- Not reversible by a procedure: re-delivering the event does not bring it back (it is
-- quarantined as RETRACTED). Undo, if ever needed, is a reviewed manual change.
-- Runbook: docs/runbooks/quarantine-spike.md
USE ROLE SRP_<% env %>_OWNER;
USE DATABASE SRP_<% env %>;
USE WAREHOUSE SRP_<% env %>_INGEST_WH;
ALTER SESSION SET QUERY_TAG = 'srp:<% env %>:ops:retract';

-- 1. The row that will be retracted.
SELECT
    EVENT_ID,
    EVENT_TYPE AS event_kind,
    OCCURRED_AT,
    _LOAD_BATCH_ID,
    _SOURCE_FILE,
    _SOURCE_FILE_ROW_NUMBER
FROM CLEAN.BILLING_EVENTS
WHERE '<% source %>' = 'billing' AND EVENT_ID = '<% event_id %>'
UNION ALL
SELECT
    EVENT_ID,
    EVENT_NAME AS event_kind,
    OCCURRED_AT,
    _LOAD_BATCH_ID,
    _SOURCE_FILE,
    _SOURCE_FILE_ROW_NUMBER
FROM CLEAN.PRODUCT_USAGE_EVENTS
WHERE '<% source %>' = 'usage' AND EVENT_ID = '<% event_id %>';

-- 2. Retract.
CALL OPS.SP_RETRACT_EVENT('<% event_id %>', '<% source %>', '<% reason %>');
