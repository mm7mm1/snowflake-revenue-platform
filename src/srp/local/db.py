"""DuckDB connection handling and DDL for the RAW, CLEAN, QUARANTINE and OPS layers.

Table and column names follow docs/specification.md section 3 in lower case. The only
addition is `_raw_seq` on the two event RAW tables, which stands in for a stream offset.
The local warehouse is disposable (`srp reset-local`), so there are no in-place migrations;
a schema version check refuses a DuckDB file built by an older DDL.
"""

from __future__ import annotations

from datetime import UTC, datetime, timedelta
from pathlib import Path

import duckdb

from srp.local.errors import PipelineError

DEFAULT_DB_PATH = Path("data/local/warehouse.duckdb")

CRM_V1_COLUMNS: tuple[str, ...] = (
    "account_id",
    "account_name",
    "billing_customer_id",
    "segment",
    "industry",
    "country_code",
    "region",
    "owner_email",
    "employee_band",
    "is_deleted",
    "modified_at",
)
FX_COLUMNS: tuple[str, ...] = ("rate_date", "currency", "rate_to_usd", "published_at")
CSV_METADATA_COLUMNS: tuple[str, ...] = (
    "_source_file",
    "_source_file_row_number",
    "_ingested_at",
    "_load_batch_id",
)

_EVENT_RAW_COLUMNS = """
    raw_line VARCHAR NOT NULL,
    _source_file VARCHAR NOT NULL,
    _source_file_row_number BIGINT NOT NULL,
    _source_file_content_key VARCHAR,
    _source_file_last_modified TIMESTAMPTZ,
    _load_batch_id VARCHAR NOT NULL,
    _ingested_at TIMESTAMPTZ NOT NULL,
    -- Set only on lines appended by a quarantine replay (lineage to the original record).
    _replay_of_quarantine_id VARCHAR,
    -- Simulation only: Snowflake tracks consumption with an append-only stream offset.
    _raw_seq BIGINT NOT NULL
"""

_CSV_METADATA_DDL = """
    _source_file VARCHAR NOT NULL,
    _source_file_row_number BIGINT NOT NULL,
    _ingested_at TIMESTAMPTZ NOT NULL,
    _load_batch_id VARCHAR NOT NULL
"""

# quarantine_id = sha256(_load_batch_id|_source_file|_source_file_row_number|error_code) is
# the idempotency key: reprocessing the same RAW row never duplicates its record.
_QUARANTINE_COLUMNS = """
    quarantine_id VARCHAR PRIMARY KEY,
    raw_line VARCHAR,
    error_code VARCHAR NOT NULL,
    error_detail VARCHAR,
    event_id VARCHAR,
    _source_file VARCHAR,
    _source_file_row_number BIGINT,
    _load_batch_id VARCHAR,
    _cdc_batch_id VARCHAR NOT NULL,
    quarantined_at TIMESTAMPTZ NOT NULL,
    resolved_at TIMESTAMPTZ,
    resolution VARCHAR
"""

DDL: tuple[str, ...] = (
    "CREATE SCHEMA IF NOT EXISTS raw",
    "CREATE SCHEMA IF NOT EXISTS clean",
    "CREATE SCHEMA IF NOT EXISTS quarantine",
    "CREATE SCHEMA IF NOT EXISTS ops",
    f"CREATE TABLE IF NOT EXISTS raw.billing_events ({_EVENT_RAW_COLUMNS})",
    f"CREATE TABLE IF NOT EXISTS raw.product_usage_events ({_EVENT_RAW_COLUMNS})",
    "CREATE TABLE IF NOT EXISTS raw.crm_accounts ("
    + ", ".join(f"{c} VARCHAR" for c in CRM_V1_COLUMNS)
    + f", {_CSV_METADATA_DDL})",
    "CREATE TABLE IF NOT EXISTS raw.fx_rates ("
    + ", ".join(f"{c} VARCHAR" for c in FX_COLUMNS)
    + f", {_CSV_METADATA_DDL})",
    """
    CREATE TABLE IF NOT EXISTS clean.billing_events (
        event_id VARCHAR PRIMARY KEY,
        event_type VARCHAR NOT NULL,
        schema_version INTEGER NOT NULL,
        occurred_at TIMESTAMPTZ NOT NULL,
        emitted_at TIMESTAMPTZ NOT NULL,
        entity_type VARCHAR NOT NULL,
        entity_id VARCHAR NOT NULL,
        entity_version BIGINT NOT NULL,
        supersedes_event_id VARCHAR,
        payload JSON NOT NULL,
        payload_hash VARCHAR NOT NULL,
        _load_batch_id VARCHAR NOT NULL,
        _source_file VARCHAR NOT NULL,
        _source_file_row_number BIGINT NOT NULL,
        _ingested_at TIMESTAMPTZ NOT NULL,
        _cdc_batch_id VARCHAR NOT NULL,
        _cdc_processed_at TIMESTAMPTZ NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS clean.product_usage_events (
        event_id VARCHAR PRIMARY KEY,
        event_name VARCHAR NOT NULL,
        occurred_at TIMESTAMPTZ NOT NULL,
        received_at TIMESTAMPTZ NOT NULL,
        customer_id VARCHAR NOT NULL,
        user_id VARCHAR NOT NULL,
        payload JSON NOT NULL,
        payload_hash VARCHAR NOT NULL,
        _load_batch_id VARCHAR NOT NULL,
        _source_file VARCHAR NOT NULL,
        _source_file_row_number BIGINT NOT NULL,
        _ingested_at TIMESTAMPTZ NOT NULL,
        _cdc_batch_id VARCHAR NOT NULL,
        _cdc_processed_at TIMESTAMPTZ NOT NULL
    )
    """,
    f"CREATE TABLE IF NOT EXISTS quarantine.billing_events_rejected ({_QUARANTINE_COLUMNS})",
    f"CREATE TABLE IF NOT EXISTS quarantine.product_usage_events_rejected ({_QUARANTINE_COLUMNS})",
    """
    CREATE TABLE IF NOT EXISTS ops.ingestion_batches (
        batch_id VARCHAR PRIMARY KEY,
        source VARCHAR NOT NULL,
        started_at TIMESTAMPTZ NOT NULL,
        finished_at TIMESTAMPTZ,
        status VARCHAR NOT NULL,
        files_seen BIGINT,
        files_loaded BIGINT,
        files_skipped BIGINT,
        files_failed BIGINT,
        rows_loaded BIGINT,
        error_class VARCHAR,
        error_message VARCHAR
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS ops.file_load_audit (
        batch_id VARCHAR NOT NULL,
        source VARCHAR NOT NULL,
        file_name VARCHAR NOT NULL,
        file_content_key VARCHAR,
        status VARCHAR NOT NULL,
        rows_parsed BIGINT,
        rows_loaded BIGINT,
        first_error VARCHAR,
        logged_at TIMESTAMPTZ NOT NULL
    )
    """,
    # Stands in for COPY load metadata: one row per (path, content) that loaded successfully.
    """
    CREATE TABLE IF NOT EXISTS ops.file_registry (
        file_name VARCHAR NOT NULL,
        file_content_key VARCHAR NOT NULL,
        source VARCHAR NOT NULL,
        load_batch_id VARCHAR NOT NULL,
        rows_loaded BIGINT NOT NULL,
        loaded_at TIMESTAMPTZ NOT NULL,
        PRIMARY KEY (file_name, file_content_key)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS ops.schema_evolution_log (
        table_name VARCHAR NOT NULL,
        column_name VARCHAR NOT NULL,
        column_type VARCHAR NOT NULL,
        source_file VARCHAR NOT NULL,
        load_batch_id VARCHAR NOT NULL,
        detected_at TIMESTAMPTZ NOT NULL
    )
    """,
    # Stands in for the append-only stream offset on each event RAW table.
    """
    CREATE TABLE IF NOT EXISTS ops.cdc_offsets (
        source VARCHAR PRIMARY KEY,
        last_raw_seq BIGINT NOT NULL,
        last_cdc_batch_id VARCHAR,
        updated_at TIMESTAMPTZ NOT NULL
    )
    """,
    # Operator retractions of CLEAN rows (OPS.SP_RETRACT_EVENT). Incremental models read it
    # as a change source: retracted_at is its own monotonic clock, occurred_at the date hit.
    """
    CREATE TABLE IF NOT EXISTS ops.event_retractions (
        event_id VARCHAR NOT NULL,
        source VARCHAR NOT NULL,
        occurred_at TIMESTAMPTZ NOT NULL,
        retracted_at TIMESTAMPTZ NOT NULL,
        reason VARCHAR NOT NULL,
        retracted_by VARCHAR NOT NULL,
        PRIMARY KEY (source, event_id)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS ops.cdc_runs (
        cdc_batch_id VARCHAR NOT NULL,
        source VARCHAR NOT NULL,
        started_at TIMESTAMPTZ NOT NULL,
        finished_at TIMESTAMPTZ,
        rows_read BIGINT,
        rows_inserted BIGINT,
        rows_duplicate BIGINT,
        rows_quarantined BIGINT,
        status VARCHAR NOT NULL
    )
    """,
)


def connect(db_path: Path | str, *, read_only: bool = False) -> duckdb.DuckDBPyConnection:
    """Open the local warehouse with UTC session time so TIMESTAMPTZ -> DATE is deterministic."""
    path = Path(db_path)
    if not read_only:
        path.parent.mkdir(parents=True, exist_ok=True)
    conn = duckdb.connect(str(path), read_only=read_only)
    conn.execute("SET TimeZone = 'UTC'")
    return conn


# Bump whenever DDL changes a table that already exists. CREATE TABLE IF NOT EXISTS keeps an
# older table as it is, so a warehouse built by an earlier version would fail later with
# confusing binder errors instead of at startup. New columns of the dbt incremental facts need
# no bump: dbt appends them (docs/data-model.md, "Incremental models").
LOCAL_SCHEMA_VERSION = 2


class StaleLocalWarehouseError(PipelineError):
    """The DuckDB file was created by an older version of the local DDL."""

    def __init__(self, message: str) -> None:
        super().__init__("DEPLOY_FAILED", message)


def _stored_schema_version(conn: duckdb.DuckDBPyConnection) -> int | None:
    exists = conn.execute(
        """
        SELECT count(*) FROM information_schema.tables
        WHERE table_schema = 'ops' AND table_name = 'local_schema_version'
        """
    ).fetchone()
    if not exists or exists[0] == 0:
        return None
    row = conn.execute("SELECT max(version) FROM ops.local_schema_version").fetchone()
    return None if row is None or row[0] is None else int(row[0])


def _has_existing_tables(conn: duckdb.DuckDBPyConnection) -> bool:
    row = conn.execute(
        """
        SELECT count(*) FROM information_schema.tables
        WHERE table_schema IN ('raw', 'clean', 'quarantine', 'ops')
        """
    ).fetchone()
    return bool(row and row[0])


def ensure_schema(conn: duckdb.DuckDBPyConnection) -> None:
    stored = _stored_schema_version(conn)
    if stored is None and _has_existing_tables(conn):
        stored = 1
    if stored is not None and stored != LOCAL_SCHEMA_VERSION:
        msg = (
            f"local warehouse schema version {stored} does not match the code "
            f"({LOCAL_SCHEMA_VERSION}); the local warehouse is disposable: run "
            "`srp reset-local` (or delete the DuckDB file) and re-run"
        )
        raise StaleLocalWarehouseError(msg)
    for statement in DDL:
        conn.execute(statement)
    conn.execute("CREATE TABLE IF NOT EXISTS ops.local_schema_version (version INTEGER NOT NULL)")
    if stored is None:
        conn.execute("INSERT INTO ops.local_schema_version VALUES (?)", [LOCAL_SCHEMA_VERSION])


def utc_now() -> datetime:
    return datetime.now(UTC)


def next_timestamp(previous: datetime | None) -> datetime:
    """Wall-clock time forced strictly above `previous`.

    Ordering rules (first copy wins, incremental watermarks) depend on load and CDC
    timestamps being strictly monotonic, which a fast local run cannot guarantee from the
    clock alone.
    """
    now = utc_now()
    if previous is not None and now <= previous:
        return previous + timedelta(microseconds=1)
    return now


def quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def table_columns(conn: duckdb.DuckDBPyConnection, schema: str, table: str) -> list[str]:
    rows = conn.execute(
        """
        SELECT column_name FROM information_schema.columns
        WHERE table_schema = ? AND table_name = ? ORDER BY ordinal_position
        """,
        [schema, table],
    ).fetchall()
    return [str(r[0]) for r in rows]


def scalar(conn: duckdb.DuckDBPyConnection, sql: str, params: list[object] | None = None) -> object:
    row = conn.execute(sql, params or []).fetchone()
    return None if row is None else row[0]


def max_timestamp(conn: duckdb.DuckDBPyConnection, sql: str) -> datetime | None:
    value = scalar(conn, sql)
    if value is None:
        return None
    if not isinstance(value, datetime):
        raise TypeError(f"expected a timestamp from {sql!r}, got {type(value).__name__}")
    return value
