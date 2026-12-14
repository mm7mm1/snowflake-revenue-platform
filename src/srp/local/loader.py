"""LOCAL SIMULATION of `COPY INTO RAW.<table>` with load metadata and SKIP_FILE.

Semantics mirrored from Snowflake (docs/specification.md sections 3.1, 3.3, 3.7):
- Load metadata: `ops.file_registry` holds (path, content hash) of every file that loaded.
  Same path and content -> SKIPPED_ALREADY_LOADED; changed content under the same path or
  a new path -> loaded. `force=True` ignores the registry like `FORCE = TRUE`.
- ON_ERROR = SKIP_FILE: a structurally unreadable file (invalid UTF-8, CSV field-count
  mismatch, unexpected FX header, missing file) is LOAD_FAILED on its own; the other files
  of the batch still load and the batch ends PARTIAL. Failed files are not registered, so
  the next run retries them.
- JSON lines are stored as text (`raw_line`), never parsed here; parsing happens in CDC.
- CRM CSV is matched by column name (case-insensitive); unknown header columns are added as
  VARCHAR and logged to `ops.schema_evolution_log` (ENABLE_SCHEMA_EVOLUTION).
- Each source is one batch and one DuckDB transaction (a COPY statement is atomic); a crash
  rolls back the data, the registry and the audit rows and marks the batch FAILED.

Local-only: `_raw_seq` is a monotonically increasing row sequence used as stream offset, and
each file gets its own strictly increasing `_ingested_at` so that delivery order is preserved
in the CDC ordering key.
"""

from __future__ import annotations

import csv
import hashlib
import io
import os
from collections.abc import Iterable, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal

import duckdb

from srp.local.db import (
    CSV_METADATA_COLUMNS,
    FX_COLUMNS,
    ensure_schema,
    max_timestamp,
    next_timestamp,
    quote_ident,
    scalar,
    table_columns,
    utc_now,
)
from srp.local.errors import ErrorClass, InjectedFaultError, PipelineError
from srp.local.manifest import SOURCES, Delivery, LandingSource, plan_deliveries

FileStatus = Literal["LOADED", "SKIPPED_ALREADY_LOADED", "LOAD_FAILED"]
BatchStatus = Literal["RUNNING", "SUCCEEDED", "FAILED", "PARTIAL"]

FAIL_AFTER_FILES_ENV = "SRP_LOAD_FAIL_AFTER_FILES"


@dataclass(frozen=True)
class FileOutcome:
    path: str
    content_key: str | None
    status: FileStatus
    rows_parsed: int
    rows_loaded: int
    first_error: str | None = None
    error_class: ErrorClass | None = None


@dataclass
class BatchResult:
    batch_id: str
    source: str
    status: BatchStatus
    files: list[FileOutcome] = field(default_factory=list)
    error_class: ErrorClass | None = None
    error_message: str | None = None

    def count(self, status: FileStatus) -> int:
        return sum(1 for f in self.files if f.status == status)

    @property
    def rows_loaded(self) -> int:
        return sum(f.rows_loaded for f in self.files)

    def summary(self) -> str:
        return (
            f"{self.source}: batch {self.batch_id} {self.status} - files seen {len(self.files)}, "
            f"loaded {self.count('LOADED')}, skipped {self.count('SKIPPED_ALREADY_LOADED')}, "
            f"failed {self.count('LOAD_FAILED')}, rows loaded {self.rows_loaded}"
        )


@dataclass
class LoadResult:
    batches: list[BatchResult]
    ignored_paths: list[str]
    from_manifest: bool

    @property
    def has_failures(self) -> bool:
        return any(b.status in ("FAILED", "PARTIAL") for b in self.batches)


class FileRejectedError(Exception):
    """A file cannot be read as a whole (the SKIP_FILE case)."""

    def __init__(self, message: str, rows_parsed: int = 0, error_class: ErrorClass = "LOAD_FAILED"):
        super().__init__(message)
        self.rows_parsed = rows_parsed
        self.error_class: ErrorClass = error_class


@dataclass(frozen=True)
class ParsedFile:
    columns: list[str]
    rows: list[list[str | None]]
    row_numbers: list[int]


def load_landing(
    conn: duckdb.DuckDBPyConnection,
    landing: Path,
    *,
    until: datetime | None = None,
    force: bool = False,
    sources: Sequence[LandingSource] | None = None,
    fail_after_files: int | None = None,
) -> LoadResult:
    """Load every delivery up to `until` into RAW, one batch per source.

    `fail_after_files` (or env SRP_LOAD_FAIL_AFTER_FILES) raises InjectedFaultError after
    that many files of a batch have loaded, before commit, to prove the batch is atomic.
    """
    ensure_schema(conn)
    plan = plan_deliveries(landing, until)
    if fail_after_files is None and os.environ.get(FAIL_AFTER_FILES_ENV):
        fail_after_files = int(os.environ[FAIL_AFTER_FILES_ENV])
    selected = list(sources) if sources is not None else list(SOURCES)
    batches: list[BatchResult] = []
    for source in selected:
        deliveries = [d for d in plan.deliveries if d.source == source]
        if deliveries:
            batch = _SourceBatch(conn, landing, source, force=force)
            batches.append(batch.run(deliveries, fail_after_files))
    return LoadResult(batches, plan.ignored_paths, plan.from_manifest)


class _SourceBatch:
    """One COPY-equivalent run for one source: one batch id, one transaction."""

    def __init__(
        self,
        conn: duckdb.DuckDBPyConnection,
        landing: Path,
        source: LandingSource,
        *,
        force: bool,
    ) -> None:
        self.conn = conn
        self.landing = landing
        self.source = source
        self.force = force
        self.started_at = utc_now()
        self.batch_id = f"load-{source.name}-{self.started_at:%Y%m%dT%H%M%S%f}Z"
        self.result = BatchResult(self.batch_id, source.name, "RUNNING")
        self.last_ingested: datetime | None = None
        # A stage holds one object per path, so one COPY reads a path at most once even with
        # FORCE; a re-delivered name in the manifest must not load twice into one batch (it
        # would duplicate the RAW row identity batch + file + row).
        self.loaded_paths: set[str] = set()

    def run(self, deliveries: list[Delivery], fail_after_files: int | None) -> BatchResult:
        conn = self.conn
        conn.execute(
            "INSERT INTO ops.ingestion_batches (batch_id, source, started_at, status) "
            "VALUES (?, ?, ?, 'RUNNING')",
            [self.batch_id, self.source.name, self.started_at],
        )
        conn.execute("BEGIN TRANSACTION")
        try:
            self.last_ingested = max_timestamp(
                conn,
                f"SELECT max(_ingested_at) FROM raw.{self.source.name}",  # noqa: S608
            )
            for delivery in deliveries:
                self.result.files.append(self._load_file(delivery))
                loaded = self.result.count("LOADED")
                if fail_after_files is not None and loaded >= fail_after_files:
                    raise InjectedFaultError(f"injected load failure after {loaded} file(s)")
            self._finish()
            conn.execute("COMMIT")
        except Exception as exc:
            conn.execute("ROLLBACK")
            message = f"{type(exc).__name__}: {exc}"
            conn.execute(
                "UPDATE ops.ingestion_batches SET status = 'FAILED', finished_at = ?, "
                "error_class = 'LOAD_FAILED', error_message = ? WHERE batch_id = ?",
                [utc_now(), message[:4000], self.batch_id],
            )
            self.result.status = "FAILED"
            raise PipelineError(
                "LOAD_FAILED", f"{self.source.name} batch {self.batch_id} rolled back: {message}"
            ) from exc
        return self.result

    def _finish(self) -> None:
        result = self.result
        failed = [f for f in result.files if f.status == "LOAD_FAILED"]
        if not failed:
            result.status = "SUCCEEDED"
        elif len(failed) == len(result.files):
            result.status = "FAILED"
        else:
            result.status = "PARTIAL"
        if failed:
            result.error_class = failed[0].error_class or "LOAD_FAILED"
            more = f" (+{len(failed) - 1} more)" if len(failed) > 1 else ""
            result.error_message = f"{failed[0].path}: {failed[0].first_error}{more}"
        logged_at = utc_now()
        for f in result.files:
            self.conn.execute(
                "INSERT INTO ops.file_load_audit VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                [
                    result.batch_id,
                    result.source,
                    f.path,
                    f.content_key,
                    f.status,
                    f.rows_parsed,
                    f.rows_loaded,
                    f.first_error,
                    logged_at,
                ],
            )
        self.conn.execute(
            """
            UPDATE ops.ingestion_batches SET status = ?, finished_at = ?, files_seen = ?,
                files_loaded = ?, files_skipped = ?, files_failed = ?, rows_loaded = ?,
                error_class = ?, error_message = ?
            WHERE batch_id = ?
            """,
            [
                result.status,
                utc_now(),
                len(result.files),
                result.count("LOADED"),
                result.count("SKIPPED_ALREADY_LOADED"),
                len(failed),
                result.rows_loaded,
                result.error_class,
                result.error_message,
                result.batch_id,
            ],
        )

    def _load_file(self, delivery: Delivery) -> FileOutcome:
        path = delivery.path
        file_path = (self.landing / path).resolve()
        if not file_path.is_relative_to(self.landing.resolve()):
            return _failed(path, None, "path escapes the landing root")
        if not file_path.is_file():
            return _failed(path, None, "file not found", error_class="SOURCE_MISSING")
        content = file_path.read_bytes()
        content_key = hashlib.sha256(content).hexdigest()
        if path in self.loaded_paths or (not self.force and self._is_registered(path, content_key)):
            return FileOutcome(path, content_key, "SKIPPED_ALREADY_LOADED", 0, 0)
        try:
            parsed = _parse(self.source, content)
        except FileRejectedError as rejected:
            return _failed(
                path, content_key, str(rejected), rejected.rows_parsed, rejected.error_class
            )

        ingested_at = next_timestamp(self.last_ingested)
        self.last_ingested = ingested_at
        if self.source.file_format == "jsonl":
            # The object store's last-modified time is the delivery time in the simulation.
            last_modified = delivery.delivered_at or datetime.fromtimestamp(
                file_path.stat().st_mtime, tz=UTC
            )
            self._insert_lines(path, content_key, last_modified, ingested_at, parsed)
        else:
            self._evolve_schema(parsed.columns, path, ingested_at)
            self._insert_csv(path, ingested_at, parsed)
        rows = len(parsed.rows)
        self.loaded_paths.add(path)
        self.conn.execute(
            "INSERT INTO ops.file_registry VALUES (?, ?, ?, ?, ?, ?) "
            "ON CONFLICT (file_name, file_content_key) DO UPDATE SET "
            "load_batch_id = excluded.load_batch_id, rows_loaded = excluded.rows_loaded, "
            "loaded_at = excluded.loaded_at",
            [path, content_key, self.source.name, self.batch_id, rows, ingested_at],
        )
        return FileOutcome(path, content_key, "LOADED", rows, rows)

    def _is_registered(self, path: str, content_key: str) -> bool:
        found = scalar(
            self.conn,
            "SELECT count(*) FROM ops.file_registry WHERE file_name = ? AND file_content_key = ?",
            [path, content_key],
        )
        return bool(found)

    def _insert_lines(
        self,
        path: str,
        content_key: str,
        last_modified: datetime,
        ingested_at: datetime,
        parsed: ParsedFile,
    ) -> None:
        if not parsed.rows:
            return
        table = f"raw.{self.source.name}"
        start = int(str(scalar(self.conn, f"SELECT coalesce(max(_raw_seq), 0) FROM {table}")))  # noqa: S608
        self.conn.execute(
            f"""
            INSERT INTO {table} (raw_line, _source_file, _source_file_row_number,
                _source_file_content_key, _source_file_last_modified, _load_batch_id,
                _ingested_at, _raw_seq)
            SELECT unnest($lines), $path, unnest($numbers), $content_key, $last_modified,
                $batch_id, $ingested_at, unnest($sequence)
            """,
            {
                "lines": [row[0] for row in parsed.rows],
                "path": path,
                "numbers": parsed.row_numbers,
                "content_key": content_key,
                "last_modified": last_modified,
                "batch_id": self.batch_id,
                "ingested_at": ingested_at,
                "sequence": list(range(start + 1, start + 1 + len(parsed.rows))),
            },
        )

    def _evolve_schema(self, header: Iterable[str], path: str, detected_at: datetime) -> None:
        table = self.source.name
        existing = set(table_columns(self.conn, "raw", table))
        for column in header:
            if column in existing:
                continue
            self.conn.execute(f"ALTER TABLE raw.{table} ADD COLUMN {quote_ident(column)} VARCHAR")
            self.conn.execute(
                "INSERT INTO ops.schema_evolution_log VALUES (?, ?, 'VARCHAR', ?, ?, ?)",
                [f"raw.{table}", column, path, self.batch_id, detected_at],
            )
            existing.add(column)

    def _insert_csv(self, path: str, ingested_at: datetime, parsed: ParsedFile) -> None:
        if not parsed.rows:
            return
        columns = parsed.columns
        target = ", ".join([*(quote_ident(c) for c in columns), *CSV_METADATA_COLUMNS])
        values = ", ".join(f"unnest($c{i})" for i in range(len(columns)))
        params: dict[str, object] = {
            f"c{i}": values_list for i, values_list in enumerate(_columns_as_lists(parsed))
        }
        params.update(
            {
                "path": path,
                "numbers": parsed.row_numbers,
                "ingested_at": ingested_at,
                "batch": self.batch_id,
            }
        )
        self.conn.execute(
            f"INSERT INTO raw.{self.source.name} ({target}) "
            f"SELECT {values}, $path, unnest($numbers), $ingested_at, $batch",
            params,
        )


def _failed(
    path: str,
    content_key: str | None,
    message: str,
    rows_parsed: int = 0,
    error_class: ErrorClass = "LOAD_FAILED",
) -> FileOutcome:
    return FileOutcome(path, content_key, "LOAD_FAILED", rows_parsed, 0, message, error_class)


def _parse(source: LandingSource, content: bytes) -> ParsedFile:
    text = _decode(content)
    if source.file_format == "jsonl":
        return _parse_jsonl(text)
    if source.file_format == "crm_csv":
        return _parse_csv(text, expected_header=None)
    return _parse_csv(text, expected_header=FX_COLUMNS)


def _decode(content: bytes) -> str:
    try:
        return content.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise FileRejectedError(f"invalid UTF-8 at byte {exc.start}") from exc


def _parse_jsonl(text: str) -> ParsedFile:
    # Blank lines are skipped (file format SKIP_BLANK_LINES = TRUE); row numbers stay physical.
    rows: list[list[str | None]] = []
    numbers: list[int] = []
    for number, line in enumerate(text.split("\n"), start=1):
        if line.strip():
            rows.append([line])
            numbers.append(number)
    return ParsedFile(["raw_line"], rows, numbers)


def _parse_csv(text: str, expected_header: Sequence[str] | None) -> ParsedFile:
    reader = csv.reader(io.StringIO(text, newline=""), strict=True)
    rows: list[list[str | None]] = []
    numbers: list[int] = []
    try:
        header_row = next(reader, None)
        if header_row is None:
            raise FileRejectedError("empty file: header row missing")
        header = [h.strip().lower() for h in header_row]
        if any(not h for h in header) or len(set(header)) != len(header):
            raise FileRejectedError(f"invalid header: {header_row}")
        if expected_header is not None and header != list(expected_header):
            raise FileRejectedError(f"unexpected header {header}, expected {list(expected_header)}")
        reserved = sorted(set(header) & set(CSV_METADATA_COLUMNS))
        if reserved:
            raise FileRejectedError(f"header uses reserved metadata column(s): {reserved}")
        for values in reader:
            if not values:
                continue
            if len(values) != len(header):
                raise FileRejectedError(
                    f"row {reader.line_num} has {len(values)} fields, header has {len(header)}",
                    rows_parsed=len(rows),
                )
            # EMPTY_FIELD_AS_NULL = TRUE (the CSV file format default).
            rows.append([v if v != "" else None for v in values])
            numbers.append(reader.line_num)
    except csv.Error as exc:
        raise FileRejectedError(
            f"CSV parse error at line {reader.line_num}: {exc}", len(rows)
        ) from exc
    return ParsedFile(header, rows, numbers)


def _columns_as_lists(parsed: ParsedFile) -> list[list[str | None]]:
    return [[row[i] for row in parsed.rows] for i in range(len(parsed.columns))]
