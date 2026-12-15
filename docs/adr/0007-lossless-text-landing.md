# ADR 0007: Land JSON as text, parse and quarantine in CDC

Status: Accepted

## Context
Billing files can contain truncated or invalid JSON lines. Options: load with a JSON file
format (`ON_ERROR = CONTINUE` drops bad lines), `PARSE_JSON` in a COPY transformation (fails
the line), or load each line as text.

`TRY_PARSE_JSON` is not in the list of functions supported by COPY transformations, and
`VALIDATE()` behaviour for transformed COPY is inconsistently documented.

## Decision
Load each line as `RAW_LINE VARCHAR` using a CSV file format with `FIELD_DELIMITER = NONE`,
`ESCAPE_UNENCLOSED_FIELD = NONE` and no enclosure, plus `METADATA$` columns. The CDC
procedure parses with `TRY_PARSE_JSON`; failures go to quarantine with `INVALID_JSON` and
the original text, file name and row number.

## Consequences
- RAW never loses a record; every RAW line is accounted for as clean, duplicate or
  quarantined (tested by a dbt singular test).
- VARIANT appears from CLEAN onwards; RAW is cheap text storage and the replay source.
- File-level corruption (for example invalid encoding) still fails the file; the load
  procedure isolates it with a per-file COPY after the chunk COPY aborts, and audits it as
  `LOAD_FAILED` (amended 2026-12-15, previously `ON_ERROR = SKIP_FILE`).
