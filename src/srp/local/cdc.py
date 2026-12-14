"""LOCAL SIMULATION of the RAW -> CLEAN CDC step (stream + task), spec section 3.2.

Rules 1-6 as implemented here:
1. New RAW rows are those with `_raw_seq` above the offset in `ops.cdc_offsets` (the
   append-only stream offset in Snowflake).
2. `try_parse_json` (TRY_PARSE_JSON equivalent); failures -> quarantine `INVALID_JSON`.
3. Contract validation (`srp.local.contract`) -> quarantine `CONTRACT_VIOLATION`.
4. Within the batch the first copy per `event_id` ordered by
   (`_ingested_at`, `_source_file`, `_source_file_row_number`) is kept. A later copy with an
   identical payload hash is a duplicate; a later copy with a different hash is quarantined
   as `PAYLOAD_CONFLICT`, exactly as it would be had it arrived in a later batch, so the
   result does not depend on how deliveries are batched.
5. `MERGE` into CLEAN on `event_id`, insert only. Matched with a different payload hash ->
   `PAYLOAD_CONFLICT`.
6. CLEAN, QUARANTINE, the `ops.cdc_runs` row and the offset commit in one DuckDB
   transaction. Any failure rolls all of it back (a FAILED run row is written afterwards).

Quarantine inserts are keyed by (error_code, _load_batch_id, _source_file,
_source_file_row_number), so reprocessing from offset 0 (stale-stream recovery) is
idempotent.
"""

from __future__ import annotations

import hashlib
import json
import os
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, Final, Literal

import duckdb

from srp.local.contract import (
    INVALID_JSON,
    try_parse_json,
    validate_billing_event,
    validate_usage_event,
)
from srp.local.db import ensure_schema, max_timestamp, next_timestamp, scalar, utc_now
from srp.local.errors import InjectedFaultError, PipelineError

FaultPoint = Literal["after_merge", "after_quarantine", "before_commit"]
FAULT_POINTS: Final[tuple[str, ...]] = ("after_merge", "after_quarantine", "before_commit")
FAIL_AT_ENV: Final = "SRP_CDC_FAIL_AT"


@dataclass(frozen=True)
class CdcSource:
    name: str
    # (column, DuckDB type) taken from the top level of the parsed event, in CLEAN order.
    fields: tuple[tuple[str, str], ...]
    validate: Callable[[Any], list[str]]
    keeps_row_number: bool

    @property
    def raw_table(self) -> str:
        return f"raw.{self.name}"

    @property
    def clean_table(self) -> str:
        return f"clean.{self.name}"

    @property
    def quarantine_table(self) -> str:
        return f"quarantine.{self.name}_rejected"


BILLING_CDC: Final = CdcSource(
    "billing_events",
    (
        ("event_id", "VARCHAR"),
        ("event_type", "VARCHAR"),
        ("schema_version", "INTEGER"),
        ("occurred_at", "TIMESTAMPTZ"),
        ("emitted_at", "TIMESTAMPTZ"),
        ("entity_type", "VARCHAR"),
        ("entity_id", "VARCHAR"),
        ("entity_version", "BIGINT"),
        ("supersedes_event_id", "VARCHAR"),
    ),
    validate_billing_event,
    keeps_row_number=True,
)
USAGE_CDC: Final = CdcSource(
    "product_usage_events",
    (
        ("event_id", "VARCHAR"),
        ("event_name", "VARCHAR"),
        ("occurred_at", "TIMESTAMPTZ"),
        ("received_at", "TIMESTAMPTZ"),
        ("customer_id", "VARCHAR"),
        ("user_id", "VARCHAR"),
    ),
    validate_usage_event,
    keeps_row_number=False,
)
CDC_SOURCES: Final[tuple[CdcSource, ...]] = (BILLING_CDC, USAGE_CDC)
_ALIASES: Final[dict[str, CdcSource]] = {
    "billing": BILLING_CDC,
    "billing_events": BILLING_CDC,
    "usage": USAGE_CDC,
    "product": USAGE_CDC,
    "product_usage_events": USAGE_CDC,
}


def resolve_cdc_source(name: str) -> CdcSource:
    try:
        return _ALIASES[name]
    except KeyError:
        raise ValueError(f"unknown CDC source {name!r}; expected billing or usage") from None


@dataclass(frozen=True)
class CdcResult:
    cdc_batch_id: str | None
    source: str
    rows_read: int
    rows_inserted: int
    rows_duplicate: int
    rows_quarantined: int
    offset_from: int
    offset_to: int

    def summary(self) -> str:
        if self.cdc_batch_id is None:
            return f"{self.source}: no new RAW rows after offset {self.offset_from}"
        return (
            f"{self.source}: CDC batch {self.cdc_batch_id} read {self.rows_read}, inserted "
            f"{self.rows_inserted}, duplicate {self.rows_duplicate}, quarantined "
            f"{self.rows_quarantined}, offset {self.offset_from} -> {self.offset_to}"
        )


@dataclass(frozen=True)
class _RawRow:
    seq: int
    raw_line: str
    source_file: str
    row_number: int
    load_batch_id: str
    ingested_at: datetime


@dataclass(frozen=True)
class _Reject:
    row: _RawRow
    error_code: str
    error_detail: str
    event_id: str | None


@dataclass(frozen=True)
class _Candidate:
    row: _RawRow
    event_id: str
    payload_hash: str
    parsed: dict[str, Any]


def run_cdc(
    conn: duckdb.DuckDBPyConnection,
    source: CdcSource | str = BILLING_CDC,
    *,
    reset_offset: bool = False,
    fail_at: str | None = None,
) -> CdcResult:
    """Process new RAW rows of one source into CLEAN/QUARANTINE in a single transaction.

    `reset_offset=True` reads RAW from the beginning (stale-stream recovery). `fail_at`
    (or env SRP_CDC_FAIL_AT) raises InjectedFaultError at a named point inside the transaction.
    """
    spec = resolve_cdc_source(source) if isinstance(source, str) else source
    ensure_schema(conn)
    fault = fail_at if fail_at is not None else os.environ.get(FAIL_AT_ENV) or None
    if fault is not None and fault not in FAULT_POINTS:
        raise ValueError(f"unknown fault point {fault!r}; expected one of {FAULT_POINTS}")
    started_at = utc_now()
    kind = "recover" if reset_offset else "cdc"
    batch_id = f"{kind}-{spec.name}-{started_at:%Y%m%dT%H%M%S%f}Z"
    conn.execute("BEGIN TRANSACTION")
    try:
        result = _process(conn, spec, batch_id, started_at, reset_offset=reset_offset, fault=fault)
        conn.execute("COMMIT")
    except Exception as exc:
        conn.execute("ROLLBACK")
        conn.execute(
            "INSERT INTO ops.cdc_runs (cdc_batch_id, source, started_at, finished_at, status) "
            "VALUES (?, ?, ?, ?, 'FAILED')",
            [batch_id, spec.name, started_at, utc_now()],
        )
        raise PipelineError(
            "CDC_FAILED", f"{spec.name} batch {batch_id} rolled back: {type(exc).__name__}: {exc}"
        ) from exc
    return result


def recover_stale_stream(conn: duckdb.DuckDBPyConnection, source: CdcSource | str) -> CdcResult:
    """Equivalent of recreating a stale stream with SHOW_INITIAL_ROWS and reprocessing.

    Idempotent: first copies match CLEAN with the same hash and count as duplicates, and
    quarantine rows already present are not inserted again.
    """
    return run_cdc(conn, source, reset_offset=True)


def _maybe_fail(fault: str | None, point: FaultPoint) -> None:
    if fault == point:
        raise InjectedFaultError(f"injected CDC failure at {point}")


def _process(
    conn: duckdb.DuckDBPyConnection,
    spec: CdcSource,
    batch_id: str,
    started_at: datetime,
    *,
    reset_offset: bool,
    fault: str | None,
) -> CdcResult:
    stored = scalar(conn, "SELECT last_raw_seq FROM ops.cdc_offsets WHERE source = ?", [spec.name])
    offset_from = 0 if reset_offset or stored is None else int(str(stored))
    raw_rows = [
        _RawRow(int(r[0]), str(r[1]), str(r[2]), int(r[3]), str(r[4]), r[5])
        for r in conn.execute(
            f"""
            SELECT _raw_seq, raw_line, _source_file, _source_file_row_number, _load_batch_id,
                _ingested_at
            FROM {spec.raw_table} WHERE _raw_seq > ?
            ORDER BY _ingested_at, _source_file, _source_file_row_number, _raw_seq
            """,  # noqa: S608 - table name comes from the fixed source list
            [offset_from],
        ).fetchall()
    ]
    if not raw_rows:
        # Mirrors the task's WHEN SYSTEM$STREAM_HAS_DATA guard: no run, no audit row.
        return CdcResult(None, spec.name, 0, 0, 0, 0, offset_from, offset_from)

    processed_at = next_timestamp(
        max_timestamp(conn, f"SELECT max(_cdc_processed_at) FROM {spec.clean_table}")  # noqa: S608
    )
    candidates, rejects, duplicates_in_batch = _classify(spec, raw_rows)
    _stage_candidates(conn, spec, candidates)

    matched = conn.execute(
        f"""
        SELECT c.event_id, c.payload_hash = t.payload_hash AS same_payload, t._source_file
        FROM cdc_candidates c JOIN {spec.clean_table} t ON t.event_id = c.event_id
        """  # noqa: S608
    ).fetchall()
    duplicates_vs_clean = sum(1 for m in matched if m[1])
    conflicts = {str(m[0]): str(m[2]) for m in matched if not m[1]}
    for candidate in candidates:
        clean_file = conflicts.get(candidate.event_id)
        if clean_file is not None:
            detail = f"payload hash differs from the CLEAN copy loaded from {clean_file}"
            rejects.append(_Reject(candidate.row, "PAYLOAD_CONFLICT", detail, candidate.event_id))

    clean_columns = [name for name, _ in spec.fields]
    lineage = (
        ["_source_file", "_source_file_row_number"] if spec.keeps_row_number else ["_source_file"]
    )
    insert_columns = [
        *clean_columns,
        "payload",
        "payload_hash",
        *lineage,
        "_ingested_at",
        "_cdc_batch_id",
        "_cdc_processed_at",
    ]
    insert_values = [
        *(f"c.{name}" for name in clean_columns),
        "CAST(c.raw_line AS JSON)",
        "c.payload_hash",
        *(f"c.{name}" for name in lineage),
        "c._ingested_at",
        "$batch_id",
        "$processed_at",
    ]
    conn.execute(
        f"""
        MERGE INTO {spec.clean_table} AS t USING cdc_candidates AS c ON t.event_id = c.event_id
        WHEN NOT MATCHED THEN INSERT ({", ".join(insert_columns)})
            VALUES ({", ".join(insert_values)})
        """,  # noqa: S608
        {"batch_id": batch_id, "processed_at": processed_at},
    )
    rows_inserted = len(candidates) - len(matched)
    _maybe_fail(fault, "after_merge")

    _write_quarantine(conn, spec, rejects, batch_id, processed_at)
    _maybe_fail(fault, "after_quarantine")

    offset_to = max(r.seq for r in raw_rows)
    rows_duplicate = duplicates_in_batch + duplicates_vs_clean
    if len(raw_rows) != rows_inserted + rows_duplicate + len(rejects):
        raise RuntimeError("CDC accounting mismatch: read != inserted + duplicate + quarantined")
    conn.execute(
        "INSERT INTO ops.cdc_runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'SUCCEEDED')",
        [
            batch_id,
            spec.name,
            started_at,
            utc_now(),
            len(raw_rows),
            rows_inserted,
            rows_duplicate,
            len(rejects),
        ],
    )
    conn.execute(
        """
        INSERT INTO ops.cdc_offsets VALUES (?, ?, ?, ?)
        ON CONFLICT (source) DO UPDATE SET last_raw_seq = excluded.last_raw_seq,
            last_cdc_batch_id = excluded.last_cdc_batch_id, updated_at = excluded.updated_at
        """,
        [spec.name, offset_to, batch_id, processed_at],
    )
    conn.execute("DROP TABLE cdc_candidates")
    _maybe_fail(fault, "before_commit")
    return CdcResult(
        batch_id,
        spec.name,
        len(raw_rows),
        rows_inserted,
        rows_duplicate,
        len(rejects),
        offset_from,
        offset_to,
    )


def _classify(
    spec: CdcSource, raw_rows: list[_RawRow]
) -> tuple[list[_Candidate], list[_Reject], int]:
    """Apply rules 2-4. Returns first copies, rejects and the count of identical copies."""
    first_copy: dict[str, _Candidate] = {}
    rejects: list[_Reject] = []
    duplicates = 0
    for row in raw_rows:
        parsed = try_parse_json(row.raw_line)
        if parsed is INVALID_JSON:
            rejects.append(_Reject(row, "INVALID_JSON", "TRY_PARSE_JSON returned NULL", None))
            continue
        raw_id = parsed.get("event_id") if isinstance(parsed, dict) else None
        event_id = raw_id if isinstance(raw_id, str) else None
        violations = spec.validate(parsed)
        if violations or event_id is None:
            detail = "; ".join(violations) or "missing field: event_id"
            rejects.append(_Reject(row, "CONTRACT_VIOLATION", detail, event_id))
            continue
        payload_hash = hashlib.sha256(row.raw_line.encode("utf-8")).hexdigest()
        kept = first_copy.get(event_id)
        if kept is None:
            first_copy[event_id] = _Candidate(row, event_id, payload_hash, parsed)
        elif kept.payload_hash == payload_hash:
            duplicates += 1
        else:
            detail = (
                "payload hash differs from the first copy in this batch "
                f"({kept.row.source_file} row {kept.row.row_number})"
            )
            rejects.append(_Reject(row, "PAYLOAD_CONFLICT", detail, event_id))
    return list(first_copy.values()), rejects, duplicates


def _stage_candidates(
    conn: duckdb.DuckDBPyConnection, spec: CdcSource, candidates: list[_Candidate]
) -> None:
    field_ddl = ", ".join(f"{name} {sql_type}" for name, sql_type in spec.fields)
    conn.execute(
        f"""
        CREATE OR REPLACE TEMP TABLE cdc_candidates ({field_ddl}, raw_line VARCHAR,
            payload_hash VARCHAR, _source_file VARCHAR, _source_file_row_number BIGINT,
            _ingested_at TIMESTAMPTZ)
        """
    )
    if not candidates:
        return
    params: dict[str, object] = {
        name: [c.parsed.get(name) for c in candidates] for name, _ in spec.fields
    }
    params["raw_line"] = [c.row.raw_line for c in candidates]
    params["payload_hash"] = [c.payload_hash for c in candidates]
    params["source_file"] = [c.row.source_file for c in candidates]
    params["row_number"] = [c.row.row_number for c in candidates]
    params["ingested_at"] = [c.row.ingested_at for c in candidates]
    unnests = ", ".join(f"unnest(${name}) AS {name}" for name, _ in spec.fields)
    casts = ", ".join(f"CAST({name} AS {sql_type})" for name, sql_type in spec.fields)
    conn.execute(
        f"""
        INSERT INTO cdc_candidates
        SELECT {casts}, raw_line, payload_hash, source_file, row_number, ingested_at
        FROM (SELECT {unnests}, unnest($raw_line) AS raw_line,
                unnest($payload_hash) AS payload_hash, unnest($source_file) AS source_file,
                unnest($row_number) AS row_number, unnest($ingested_at) AS ingested_at)
        """,  # noqa: S608 - column names come from the fixed source spec
        params,
    )


def _write_quarantine(
    conn: duckdb.DuckDBPyConnection,
    spec: CdcSource,
    rejects: list[_Reject],
    batch_id: str,
    quarantined_at: datetime,
) -> None:
    if not rejects:
        return
    conn.execute(
        f"""
        INSERT INTO {spec.quarantine_table} (raw_line, error_code, error_detail, event_id,
            _source_file, _source_file_row_number, _load_batch_id, _cdc_batch_id, quarantined_at)
        SELECT r.raw_line, r.error_code, r.error_detail, r.event_id, r.source_file, r.row_number,
            r.load_batch_id, $batch_id, $quarantined_at
        FROM (SELECT unnest($raw_line) AS raw_line, unnest($error_code) AS error_code,
                unnest($error_detail) AS error_detail, unnest($event_id) AS event_id,
                unnest($source_file) AS source_file, unnest($row_number) AS row_number,
                unnest($load_batch_id) AS load_batch_id) AS r
        WHERE NOT EXISTS (
            SELECT 1 FROM {spec.quarantine_table} q
            WHERE q.error_code = r.error_code AND q._load_batch_id = r.load_batch_id
              AND q._source_file = r.source_file
              AND q._source_file_row_number = r.row_number
        )
        """,  # noqa: S608
        {
            "raw_line": [r.row.raw_line for r in rejects],
            "error_code": [r.error_code for r in rejects],
            "error_detail": [r.error_detail for r in rejects],
            "event_id": [r.event_id for r in rejects],
            "source_file": [r.row.source_file for r in rejects],
            "row_number": [r.row.row_number for r in rejects],
            "load_batch_id": [r.row.load_batch_id for r in rejects],
            "batch_id": batch_id,
            "quarantined_at": quarantined_at,
        },
    )


# --- quarantine replay -------------------------------------------------------------------


@dataclass(frozen=True)
class Correction:
    """A corrected RAW line for one quarantined row; `raw_line=None` discards the row."""

    error_code: str
    load_batch_id: str
    source_file: str
    source_file_row_number: int
    raw_line: str | None


@dataclass(frozen=True)
class ReplayResult:
    batch_id: str | None
    replayed: int
    discarded: int
    not_pending: int

    def summary(self) -> str:
        return (
            f"replay batch {self.batch_id or '-'}: replayed {self.replayed}, discarded "
            f"{self.discarded}, already resolved or unknown {self.not_pending}"
        )


_EXPORT_KEYS: Final = (
    "error_code",
    "error_detail",
    "event_id",
    "load_batch_id",
    "source_file",
    "source_file_row_number",
    "raw_line",
)


def export_quarantine(conn: duckdb.DuckDBPyConnection, source: CdcSource | str, path: Path) -> int:
    """Write unresolved quarantine rows as JSONL; edit `raw_line` and feed back to replay."""
    spec = resolve_cdc_source(source) if isinstance(source, str) else source
    ensure_schema(conn)
    rows = conn.execute(
        f"""
        SELECT error_code, error_detail, event_id, _load_batch_id, _source_file,
            _source_file_row_number, raw_line
        FROM {spec.quarantine_table} WHERE resolved_at IS NULL
        ORDER BY quarantined_at, _source_file, _source_file_row_number
        """  # noqa: S608
    ).fetchall()
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(dict(zip(_EXPORT_KEYS, row, strict=True))) + "\n")
    return len(rows)


def read_corrections(path: Path) -> list[Correction]:
    corrections: list[Correction] = []
    with path.open(encoding="utf-8") as handle:
        for line in handle:
            if not line.strip():
                continue
            entry = json.loads(line)
            corrections.append(
                Correction(
                    error_code=str(entry["error_code"]),
                    load_batch_id=str(entry["load_batch_id"]),
                    source_file=str(entry["source_file"]),
                    source_file_row_number=int(entry["source_file_row_number"]),
                    raw_line=None if entry.get("raw_line") is None else str(entry["raw_line"]),
                )
            )
    return corrections


def replay_quarantine(
    conn: duckdb.DuckDBPyConnection, source: CdcSource | str, corrections: Iterable[Correction]
) -> ReplayResult:
    """Append corrected lines to RAW as a new batch tagged `replay-...` and resolve the rows.

    Only unresolved quarantine rows are replayed, so running the same corrections twice
    changes nothing the second time. Run CDC afterwards to move the replayed rows to CLEAN.
    """
    spec = resolve_cdc_source(source) if isinstance(source, str) else source
    ensure_schema(conn)
    started_at = utc_now()
    batch_id = f"replay-{spec.name}-{started_at:%Y%m%dT%H%M%S%f}Z"
    replayed = discarded = not_pending = 0
    conn.execute("BEGIN TRANSACTION")
    try:
        last_ingested = max_timestamp(conn, f"SELECT max(_ingested_at) FROM {spec.raw_table}")  # noqa: S608
        next_seq = int(
            str(scalar(conn, f"SELECT coalesce(max(_raw_seq), 0) FROM {spec.raw_table}"))  # noqa: S608
        )
        key_filter = (
            "error_code = ? AND _load_batch_id = ? AND _source_file = ? "
            "AND _source_file_row_number = ? AND resolved_at IS NULL"
        )
        for c in corrections:
            key = [c.error_code, c.load_batch_id, c.source_file, c.source_file_row_number]
            pending = scalar(
                conn,
                f"SELECT count(*) FROM {spec.quarantine_table} WHERE {key_filter}",  # noqa: S608
                key,
            )
            if not pending:
                not_pending += 1
                continue
            resolved_at = next_timestamp(last_ingested)
            last_ingested = resolved_at
            if c.raw_line is None:
                resolution = "DISCARDED"
                discarded += 1
            else:
                next_seq += 1
                conn.execute(
                    f"INSERT INTO {spec.raw_table} VALUES (?, ?, ?, NULL, NULL, ?, ?, ?)",  # noqa: S608
                    [
                        c.raw_line,
                        c.source_file,
                        c.source_file_row_number,
                        batch_id,
                        resolved_at,
                        next_seq,
                    ],
                )
                resolution = f"REPLAYED as {batch_id}"
                replayed += 1
            conn.execute(
                f"UPDATE {spec.quarantine_table} SET resolved_at = ?, resolution = ? "  # noqa: S608
                f"WHERE {key_filter}",
                [resolved_at, resolution, *key],
            )
        if replayed or discarded:
            conn.execute(
                "INSERT INTO ops.ingestion_batches VALUES "
                "(?, ?, ?, ?, 'SUCCEEDED', 0, 0, 0, 0, ?, NULL, NULL)",
                [batch_id, spec.name, started_at, utc_now(), replayed],
            )
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise
    has_batch = bool(replayed or discarded)
    return ReplayResult(batch_id if has_batch else None, replayed, discarded, not_pending)
