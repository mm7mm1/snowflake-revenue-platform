"""Schema version guard of the disposable local warehouse."""

from __future__ import annotations

from pathlib import Path

import duckdb
import pytest

from srp.local.db import LOCAL_SCHEMA_VERSION, StaleLocalWarehouseError, ensure_schema


def test_fresh_warehouse_records_schema_version(tmp_path: Path) -> None:
    conn = duckdb.connect(str(tmp_path / "w.duckdb"))
    ensure_schema(conn)
    ensure_schema(conn)  # idempotent on the same version
    rows = conn.execute("SELECT version FROM ops.local_schema_version").fetchall()
    assert rows == [(LOCAL_SCHEMA_VERSION,)]


def test_warehouse_from_older_ddl_is_refused(tmp_path: Path) -> None:
    conn = duckdb.connect(str(tmp_path / "w.duckdb"))
    # A warehouse built before the version table existed: tables present, no version row.
    conn.execute("CREATE SCHEMA clean")
    conn.execute("CREATE TABLE clean.billing_events (event_id VARCHAR)")
    with pytest.raises(StaleLocalWarehouseError, match="srp reset-local"):
        ensure_schema(conn)
