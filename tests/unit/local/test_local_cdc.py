"""Stream + task CDC simulation: rules 1-6 of spec section 3.2, replay and recovery."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from srp.local.cdc import (
    BILLING_CDC,
    USAGE_CDC,
    Correction,
    export_quarantine,
    read_corrections,
    recover_stale_stream,
    replay_quarantine,
    run_cdc,
)
from srp.local.db import connect
from srp.local.errors import PipelineError
from srp.local.loader import load_landing
from srp.local.manifest import parse_utc

LATE_FILE = "billing/events/date=2024-03-05/billing_events_20240302T090000Z_001.jsonl"
FIRST_FILE = "billing/events/date=2024-03-01/billing_events_20240301T100000Z_001.jsonl"


def snapshot(conn) -> dict[str, list[tuple]]:
    """Batch-independent content of CLEAN, QUARANTINE and offsets."""
    return {
        "clean_billing": conn.execute(
            "SELECT event_id, payload_hash, _source_file, _source_file_row_number, occurred_at "
            "FROM clean.billing_events ORDER BY event_id"
        ).fetchall(),
        "clean_usage": conn.execute(
            "SELECT event_id, payload_hash, _source_file FROM clean.product_usage_events "
            "ORDER BY event_id"
        ).fetchall(),
        "quarantine": conn.execute(
            "SELECT error_code, error_detail, event_id, _source_file, _source_file_row_number, "
            "resolved_at FROM quarantine.billing_events_rejected "
            "UNION ALL SELECT error_code, error_detail, event_id, _source_file, "
            "_source_file_row_number, resolved_at FROM quarantine.product_usage_events_rejected "
            "ORDER BY 4, 5, 1"
        ).fetchall(),
        "offsets": conn.execute(
            "SELECT source, last_raw_seq FROM ops.cdc_offsets ORDER BY source"
        ).fetchall(),
    }


def load_and_cdc(conn, landing: Path, **load_kwargs) -> None:
    load_landing(conn, landing, **load_kwargs)
    run_cdc(conn, BILLING_CDC)
    run_cdc(conn, USAGE_CDC)


def test_fixture_cdc_accounting(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing)

    billing = run_cdc(warehouse, "billing")
    usage = run_cdc(warehouse, "usage")

    assert (billing.rows_read, billing.rows_inserted, billing.rows_duplicate) == (14, 7, 4)
    assert billing.rows_quarantined == 3
    assert (usage.rows_read, usage.rows_inserted, usage.rows_duplicate) == (6, 4, 1)
    assert usage.rows_quarantined == 1
    codes = warehouse.execute(
        "SELECT error_code, event_id FROM quarantine.billing_events_rejected ORDER BY error_code"
    ).fetchall()
    assert codes == [
        ("CONTRACT_VIOLATION", "evt_0000000000000004"),
        ("INVALID_JSON", None),
        ("PAYLOAD_CONFLICT", "evt_0000000000000001"),
    ]
    runs = warehouse.execute(
        "SELECT source, rows_read, rows_inserted, rows_duplicate, rows_quarantined, status "
        "FROM ops.cdc_runs ORDER BY source"
    ).fetchall()
    assert runs == [
        ("billing_events", 14, 7, 4, 3, "SUCCEEDED"),
        ("product_usage_events", 6, 4, 1, 1, "SUCCEEDED"),
    ]


def test_clean_columns_are_typed_and_payload_is_the_raw_line(warehouse, fixture_landing):
    load_and_cdc(warehouse, fixture_landing)
    row = warehouse.execute(
        "SELECT occurred_at, entity_version, schema_version, "
        "payload->>'$.data.object.items[0].quantity', "
        "payload_hash = sha256(CAST(payload AS VARCHAR)) "
        "FROM clean.billing_events WHERE event_id = 'evt_0000000000000007'"
    ).fetchone()
    assert row == (parse_utc("2024-03-02T09:00:00Z"), 2, 1, "7", True)


def test_first_delivered_copy_wins(warehouse, fixture_landing: Path) -> None:
    load_and_cdc(warehouse, fixture_landing)
    source = warehouse.execute(
        "SELECT _source_file, _source_file_row_number FROM clean.billing_events "
        "WHERE event_id = 'evt_0000000000000003'"
    ).fetchone()
    assert source == (FIRST_FILE, 3)


def test_payload_conflict_in_later_batch_keeps_clean_untouched(warehouse, landing, make):
    original = make.billing_event("evt_1", "price.created", "price_x", make.price_obj())
    landing.add(FIRST_FILE, [original], "2024-03-01T11:00:00Z")
    load_and_cdc(warehouse, landing.root)
    clean_before = snapshot(warehouse)["clean_billing"]

    changed = make.billing_event("evt_1", "price.created", "price_x", make.price_obj(5900))
    landing.add(LATE_FILE, [changed], "2024-03-05T08:00:00Z")
    load_and_cdc(warehouse, landing.root)

    assert snapshot(warehouse)["clean_billing"] == clean_before
    rejected = warehouse.execute(
        "SELECT error_code, error_detail FROM quarantine.billing_events_rejected"
    ).fetchall()
    assert rejected == [
        ("PAYLOAD_CONFLICT", f"payload hash differs from the CLEAN copy loaded from {FIRST_FILE}")
    ]


def test_batching_does_not_change_the_result(tmp_path: Path, fixture_landing: Path) -> None:
    """One big batch and three incremental cut-offs produce the same CLEAN and QUARANTINE."""
    full = connect(tmp_path / "full.duckdb")
    load_and_cdc(full, fixture_landing)
    incremental = connect(tmp_path / "incremental.duckdb")
    for cutoff in ("2024-03-01T23:59:59Z", "2024-03-02T23:59:59Z", None):
        until = parse_utc(cutoff) if cutoff else None
        load_and_cdc(incremental, fixture_landing, until=until)

    expected = snapshot(full)
    actual = snapshot(incremental)
    # Error details name the copy the conflict was detected against, which differs between
    # "first copy in this batch" and "CLEAN copy"; codes, events and lineage must not.
    for name in ("clean_billing", "clean_usage", "offsets"):
        assert actual[name] == expected[name], name
    strip = lambda rows: [(r[0], r[2], r[3], r[4]) for r in rows]  # noqa: E731
    assert strip(actual["quarantine"]) == strip(expected["quarantine"])
    full.close()
    incremental.close()


def test_no_new_rows_means_no_run(warehouse, fixture_landing: Path) -> None:
    load_and_cdc(warehouse, fixture_landing)
    runs_before = warehouse.execute("SELECT count(*) FROM ops.cdc_runs").fetchone()[0]
    result = run_cdc(warehouse, BILLING_CDC)
    assert result.cdc_batch_id is None
    assert warehouse.execute("SELECT count(*) FROM ops.cdc_runs").fetchone()[0] == runs_before


def test_cdc_processed_at_is_monotonic_across_batches(warehouse, fixture_landing: Path) -> None:
    for cutoff in ("2024-03-01T23:59:59Z", "2024-03-02T23:59:59Z", None):
        load_and_cdc(warehouse, fixture_landing, until=parse_utc(cutoff) if cutoff else None)
    rows = warehouse.execute(
        "SELECT _cdc_batch_id, min(_cdc_processed_at), max(_cdc_processed_at) "
        "FROM clean.billing_events GROUP BY 1 ORDER BY 2"
    ).fetchall()
    assert len(rows) == 3
    assert all(r[1] == r[2] for r in rows)
    assert rows[0][1] < rows[1][1] < rows[2][1]


@pytest.mark.parametrize("fault", ["after_merge", "after_quarantine", "before_commit"])
def test_crash_rolls_back_clean_quarantine_and_offset(tmp_path, fixture_landing, fault) -> None:
    conn = connect(tmp_path / "crash.duckdb")
    load_landing(conn, fixture_landing, until=parse_utc("2024-03-01T23:59:59Z"))
    run_cdc(conn, BILLING_CDC)
    load_landing(conn, fixture_landing)
    before = snapshot(conn)

    with pytest.raises(PipelineError, match="CDC_FAILED"):
        run_cdc(conn, BILLING_CDC, fail_at=fault)

    assert snapshot(conn) == before
    failed = conn.execute("SELECT status FROM ops.cdc_runs ORDER BY started_at").fetchall()
    assert failed[-1] == ("FAILED",)

    run_cdc(conn, BILLING_CDC)
    reference = connect(tmp_path / "reference.duckdb")
    load_landing(reference, fixture_landing, until=parse_utc("2024-03-01T23:59:59Z"))
    run_cdc(reference, BILLING_CDC)
    load_landing(reference, fixture_landing)
    run_cdc(reference, BILLING_CDC)
    assert snapshot(conn) == snapshot(reference)
    conn.close()
    reference.close()


def test_fault_injection_via_environment(warehouse, fixture_landing, monkeypatch) -> None:
    load_landing(warehouse, fixture_landing)
    monkeypatch.setenv("SRP_CDC_FAIL_AT", "after_merge")
    with pytest.raises(PipelineError):
        run_cdc(warehouse, BILLING_CDC)
    assert warehouse.execute("SELECT count(*) FROM clean.billing_events").fetchone()[0] == 0


def test_stale_stream_recovery_is_idempotent(warehouse, fixture_landing: Path) -> None:
    load_and_cdc(warehouse, fixture_landing)
    before = snapshot(warehouse)

    first = recover_stale_stream(warehouse, BILLING_CDC)
    second = recover_stale_stream(warehouse, BILLING_CDC)

    assert snapshot(warehouse) == before
    assert first.rows_read == 14 and first.rows_inserted == 0 and first.offset_from == 0
    assert (second.rows_inserted, second.rows_duplicate, second.rows_quarantined) == (0, 11, 3)
    assert first.offset_to == before["offsets"][0][1]


def test_replay_quarantine_is_idempotent(warehouse, fixture_landing, tmp_path) -> None:
    load_and_cdc(warehouse, fixture_landing)
    export = tmp_path / "quarantine.jsonl"
    assert export_quarantine(warehouse, BILLING_CDC, export) == 3

    entries = [json.loads(line) for line in export.read_text().splitlines()]
    for entry in entries:
        if entry["error_code"] == "CONTRACT_VIOLATION":
            event = json.loads(entry["raw_line"])
            event["data"]["object"]["items"][0]["quantity"] = 3
            entry["raw_line"] = json.dumps(event)
        elif entry["error_code"] == "INVALID_JSON":
            entry["raw_line"] = None  # truncated copy of an event that exists: discard
    export.write_text("".join(json.dumps(e) + "\n" for e in entries))
    corrections = [c for c in read_corrections(export) if c.error_code != "PAYLOAD_CONFLICT"]

    result = replay_quarantine(warehouse, BILLING_CDC, corrections)
    assert (result.replayed, result.discarded, result.not_pending) == (1, 1, 0)
    assert result.batch_id is not None and result.batch_id.startswith("replay-")
    cdc = run_cdc(warehouse, BILLING_CDC)
    assert (cdc.rows_read, cdc.rows_inserted) == (1, 1)
    after_first = snapshot(warehouse)

    again = replay_quarantine(warehouse, BILLING_CDC, corrections)
    assert (again.replayed, again.discarded, again.not_pending) == (0, 0, 2)
    assert run_cdc(warehouse, BILLING_CDC).cdc_batch_id is None
    assert snapshot(warehouse) == after_first

    replayed = warehouse.execute(
        "SELECT c._source_file, c._source_file_row_number, r._load_batch_id "
        "FROM clean.billing_events c JOIN raw.billing_events r "
        "ON r._ingested_at = c._ingested_at AND r._source_file = c._source_file "
        "WHERE c.event_id = 'evt_0000000000000004'"
    ).fetchone()
    assert replayed == (FIRST_FILE, 5, result.batch_id)
    resolutions = warehouse.execute(
        "SELECT error_code, resolution FROM quarantine.billing_events_rejected "
        "WHERE resolved_at IS NOT NULL ORDER BY error_code"
    ).fetchall()
    assert resolutions == [
        ("CONTRACT_VIOLATION", f"REPLAYED as {result.batch_id}"),
        ("INVALID_JSON", "DISCARDED"),
    ]


def test_replay_of_unknown_row_changes_nothing(warehouse, fixture_landing) -> None:
    load_and_cdc(warehouse, fixture_landing)
    result = replay_quarantine(
        warehouse, BILLING_CDC, [Correction("INVALID_JSON", "load-x", "nope.jsonl", 1, "{}")]
    )
    assert (result.batch_id, result.replayed, result.not_pending) == (None, 0, 1)
