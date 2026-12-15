"""COPY INTO simulation: load metadata, SKIP_FILE, schema evolution, ordering, atomicity."""

from __future__ import annotations

from pathlib import Path

import pytest

from srp.local.errors import PipelineError
from srp.local.loader import load_landing
from srp.local.manifest import BILLING, CRM, parse_utc

BILLING_A = "billing/events/date=2024-03-01/billing_events_20240301T100000Z_001.jsonl"
BILLING_B = "billing/events/date=2024-03-02/billing_events_20240302T100000Z_001.jsonl"


def count(conn, sql: str) -> int:
    return conn.execute(sql).fetchone()[0]


def test_fixture_landing_loads_every_source(warehouse, fixture_landing: Path) -> None:
    result = load_landing(warehouse, fixture_landing)

    by_source = {b.source: b for b in result.batches}
    billing = by_source["billing_events"]
    assert billing.status == "SUCCEEDED"
    assert [f.status for f in billing.files].count("SKIPPED_ALREADY_LOADED") == 1
    assert billing.count("LOADED") == 4
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 14
    assert count(warehouse, "SELECT count(*) FROM raw.product_usage_events") == 6
    assert count(warehouse, "SELECT count(*) FROM raw.crm_accounts") == 3
    assert count(warehouse, "SELECT count(*) FROM raw.fx_rates") == 2
    batches = warehouse.execute(
        "SELECT source, status, files_seen, files_loaded, files_skipped, files_failed, "
        "rows_loaded FROM ops.ingestion_batches ORDER BY source"
    ).fetchall()
    assert ("billing_events", "SUCCEEDED", 5, 4, 1, 0, 14) in batches


def test_invalid_json_lines_are_loaded_as_text(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing)
    lines = [
        r[0]
        for r in warehouse.execute(
            "SELECT raw_line FROM raw.billing_events WHERE _source_file = ? "
            "ORDER BY _source_file_row_number",
            [BILLING_A],
        ).fetchall()
    ]
    assert len(lines) == 5
    assert not lines[3].endswith("}")  # the truncated line is kept verbatim


def test_rerun_skips_every_file_and_loads_nothing(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing)
    before = count(warehouse, "SELECT count(*) FROM raw.billing_events")

    second = load_landing(warehouse, fixture_landing)

    assert all(f.status == "SKIPPED_ALREADY_LOADED" for b in second.batches for f in b.files)
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == before


def test_same_name_same_content_is_skipped(warehouse, landing, make) -> None:
    line = make.billing_event("evt_1", "customer.created", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [line], "2024-03-01T11:00:00Z")
    landing.redeliver(BILLING_A, "2024-03-01T12:00:00Z")

    result = load_landing(warehouse, landing.root)

    assert [f.status for f in result.batches[0].files] == ["LOADED", "SKIPPED_ALREADY_LOADED"]
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 1


def test_changed_content_under_same_name_is_loaded(warehouse, landing, make) -> None:
    first = make.billing_event("evt_1", "customer.created", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [first], "2024-03-01T11:00:00Z")
    load_landing(warehouse, landing.root)

    second = make.billing_event("evt_2", "customer.updated", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [first, second], "2024-03-01T12:00:00Z")
    rerun = load_landing(warehouse, landing.root).batches[0]

    # Both manifest entries now point at the new content: the first loads it, the second
    # is the same name and content again.
    assert [f.status for f in rerun.files] == ["LOADED", "SKIPPED_ALREADY_LOADED"]
    assert count(warehouse, "SELECT count(DISTINCT file_content_key) FROM ops.file_registry") == 2
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 3


def test_same_content_under_new_name_is_loaded(warehouse, landing, make) -> None:
    line = make.billing_event("evt_1", "customer.created", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [line], "2024-03-01T11:00:00Z")
    landing.add(BILLING_B, [line], "2024-03-02T11:00:00Z")

    result = load_landing(warehouse, landing.root)

    assert [f.status for f in result.batches[0].files] == ["LOADED", "LOADED"]
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 2


def test_force_reloads_registered_files(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing, sources=[BILLING])
    load_landing(warehouse, fixture_landing, sources=[BILLING], force=True)
    # FORCE reloads every path once; a name delivered twice is one stage object, so loading
    # it twice into one batch would duplicate the RAW row identity (batch, file, row).
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 14 + 14
    identities = count(
        warehouse,
        "SELECT count(DISTINCT (_load_batch_id, _source_file, _source_file_row_number)) "
        "FROM raw.billing_events",
    )
    assert identities == 28


def test_invalid_utf8_file_fails_alone_and_is_retried(warehouse, landing, make) -> None:
    good = make.billing_event("evt_1", "customer.created", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [good], "2024-03-01T11:00:00Z")
    landing.add(BILLING_B, b'{"event_id": "evt_2", "name": "\xff\xfe"}\n', "2024-03-02T11:00:00Z")

    first = load_landing(warehouse, landing.root).batches[0]

    assert first.status == "PARTIAL"
    assert [f.status for f in first.files] == ["LOADED", "LOAD_FAILED"]
    assert "invalid UTF-8" in (first.files[1].first_error or "")
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 1
    row = warehouse.execute(
        "SELECT status, files_failed, error_class FROM ops.ingestion_batches"
    ).fetchone()
    assert row == ("PARTIAL", 1, "LOAD_FAILED")

    # Not registered, so the next run retries it; a fixed file then loads.
    assert load_landing(warehouse, landing.root).batches[0].files[1].status == "LOAD_FAILED"
    (landing.root / BILLING_B).write_text(good.replace("evt_1", "evt_2") + "\n")
    assert load_landing(warehouse, landing.root).batches[0].files[1].status == "LOADED"


def test_csv_field_count_mismatch_fails_only_that_file(warehouse, landing, make) -> None:
    landing.add(
        "crm/accounts/date=2024-03-01/crm_accounts_20240301.csv",
        [make.CRM_V1_HEADER, make.crm_row(1)],
        "2024-03-01T23:00:00Z",
    )
    landing.add(
        "crm/accounts/date=2024-03-02/crm_accounts_20240302.csv",
        [make.CRM_V1_HEADER, make.crm_row(2), "ACC-000003,only,three"],
        "2024-03-02T23:00:00Z",
    )

    batch = load_landing(warehouse, landing.root).batches[0]

    assert batch.status == "PARTIAL"
    assert batch.files[1].status == "LOAD_FAILED"
    assert "has 3 fields, header has 11" in (batch.files[1].first_error or "")
    assert count(warehouse, "SELECT count(*) FROM raw.crm_accounts") == 1


def test_unexpected_fx_header_fails_file(warehouse, landing) -> None:
    landing.add(
        "fx/rates/date=2024-03-01/fx_rates_20240301.csv",
        ["rate_date,currency,rate", "2024-03-01,EUR,1.08"],
        "2024-03-01T16:30:00Z",
    )
    batch = load_landing(warehouse, landing.root).batches[0]
    assert batch.status == "FAILED"
    assert "unexpected header" in (batch.files[0].first_error or "")


def test_schema_evolution_adds_column_and_logs_once(warehouse, fixture_landing, landing, make):
    load_landing(warehouse, fixture_landing, sources=[CRM])
    columns = [
        r[0]
        for r in warehouse.execute(
            "SELECT column_name FROM information_schema.columns "
            "WHERE table_schema = 'raw' AND table_name = 'crm_accounts'"
        ).fetchall()
    ]
    assert columns[-1] == "customer_tier"
    log = warehouse.execute(
        "SELECT table_name, column_name, column_type, source_file FROM ops.schema_evolution_log"
    ).fetchall()
    assert log == [
        (
            "raw.crm_accounts",
            "customer_tier",
            "VARCHAR",
            "crm/accounts/date=2024-03-02/crm_accounts_20240302.csv",
        )
    ]
    tiers = warehouse.execute(
        "SELECT account_id, customer_tier FROM raw.crm_accounts ORDER BY _ingested_at, account_id"
    ).fetchall()
    assert tiers == [("ACC-000001", None), ("ACC-000002", None), ("ACC-000002", "strategic")]


def test_csv_columns_are_matched_by_name_case_insensitively(warehouse, landing, make) -> None:
    header = make.CRM_V1_HEADER.split(",")
    reordered = [header[-1].upper(), *header[:-1]]
    values = make.crm_row(7).split(",")
    landing.add(
        "crm/accounts/date=2024-03-01/crm_accounts_20240301.csv",
        [",".join(reordered), ",".join([values[-1], *values[:-1]])],
        "2024-03-01T23:00:00Z",
    )
    load_landing(warehouse, landing.root)
    row = warehouse.execute("SELECT account_id, modified_at FROM raw.crm_accounts").fetchone()
    assert row == ("ACC-000007", "2024-03-01T00:00:00Z")


def test_missing_file_is_recorded_as_source_missing(warehouse, landing, make) -> None:
    line = make.billing_event("evt_1", "customer.created", "cus_000001", make.customer_obj())
    landing.add(BILLING_A, [line], "2024-03-01T11:00:00Z")
    landing.add(BILLING_B, [line], "2024-03-02T11:00:00Z")
    (landing.root / BILLING_B).unlink()

    batch = load_landing(warehouse, landing.root).batches[0]

    assert batch.status == "PARTIAL"
    assert batch.error_class == "SOURCE_MISSING"
    assert batch.files[1].first_error == "file not found"


def test_missing_landing_raises_source_missing(warehouse, tmp_path: Path) -> None:
    with pytest.raises(PipelineError, match="SOURCE_MISSING"):
        load_landing(warehouse, tmp_path / "does-not-exist")


def test_until_loads_deliveries_incrementally(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing, until=parse_utc("2024-03-01T23:59:59Z"))
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 5
    assert count(warehouse, "SELECT count(*) FROM raw.crm_accounts") == 2

    load_landing(warehouse, fixture_landing, until=parse_utc("2024-03-05T23:59:59Z"))
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 11

    load_landing(warehouse, fixture_landing)
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 14


def test_files_are_ingested_in_delivery_order(warehouse, fixture_landing: Path) -> None:
    load_landing(warehouse, fixture_landing)
    files = [
        r[0]
        for r in warehouse.execute(
            "SELECT _source_file FROM raw.billing_events GROUP BY _source_file "
            "ORDER BY min(_ingested_at)"
        ).fetchall()
    ]
    # The late file has an earlier emission timestamp in its name but arrived later.
    assert files == [
        BILLING_A,
        BILLING_B,
        "billing/events/date=2024-03-05/billing_events_20240302T090000Z_001.jsonl",
        "billing/events/date=2024-03-06/billing_events_20240306T100000Z_001.jsonl",
    ]
    seq = warehouse.execute(
        "SELECT _raw_seq FROM raw.billing_events ORDER BY _ingested_at, _source_file_row_number"
    ).fetchall()
    assert [s[0] for s in seq] == list(range(1, 15))
    stamps = warehouse.execute(
        "SELECT DISTINCT _source_file_last_modified FROM raw.billing_events WHERE _source_file = ?",
        [BILLING_A],
    ).fetchall()
    assert stamps == [(parse_utc("2024-03-01T11:00:00Z"),)]


def test_crash_mid_batch_rolls_back_everything(warehouse, fixture_landing: Path) -> None:
    with pytest.raises(PipelineError, match="LOAD_FAILED"):
        load_landing(warehouse, fixture_landing, sources=[BILLING], fail_after_files=2)

    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 0
    assert count(warehouse, "SELECT count(*) FROM ops.file_registry") == 0
    assert count(warehouse, "SELECT count(*) FROM ops.file_load_audit") == 0
    status = warehouse.execute("SELECT status, error_class FROM ops.ingestion_batches").fetchall()
    assert status == [("FAILED", "LOAD_FAILED")]

    retry = load_landing(warehouse, fixture_landing, sources=[BILLING])
    assert retry.batches[0].status == "SUCCEEDED"
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 14


def test_listing_fallback_without_manifest(warehouse, fixture_landing: Path) -> None:
    (fixture_landing / "_manifests" / "deliveries.jsonl").unlink()
    result = load_landing(warehouse, fixture_landing)
    assert not result.from_manifest
    assert count(warehouse, "SELECT count(*) FROM raw.billing_events") == 14
    with pytest.raises(PipelineError, match="SOURCE_MISSING"):
        load_landing(warehouse, fixture_landing, until=parse_utc("2024-03-02T00:00:00Z"))
