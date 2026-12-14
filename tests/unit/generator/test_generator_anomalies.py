"""Delivery anomalies (spec section 2.5) are injected, recorded and only where recorded."""

from __future__ import annotations

import csv
import json
from collections import Counter
from datetime import UTC, date, datetime, timedelta
from pathlib import Path
from typing import TYPE_CHECKING

from srp.contracts import Contracts, check_json_line, validate_landing

if TYPE_CHECKING:  # annotations only; fixtures come from conftest.py
    from conftest import Run

EXPECTED_TYPES = {
    "CONTRACT_VIOLATION",
    "DELAYED_EVENT",
    "DUPLICATE_EVENT",
    "DUPLICATE_FILE",
    "FX_RESTATEMENT",
    "HISTORICAL_CORRECTION",
    "INVALID_JSON",
    "LATE_FILE",
    "OUT_OF_ORDER_WITHIN_FILE",
    "RENAMED_REDELIVERY",
    "SCHEMA_DRIFT",
}


def ts(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)


def test_every_anomaly_type_is_injected_and_points_to_a_delivered_file(tiny_run: Run) -> None:
    anomalies = tiny_run.truth_rows("anomalies.csv")
    assert {row["anomaly_type"] for row in anomalies} == EXPECTED_TYPES
    manifest_paths = {entry["path"] for entry in tiny_run.manifest()}
    for row in anomalies:
        assert row["file"] in manifest_paths, row
        assert (tiny_run.landing / row["file"]).is_file(), row
        assert row["expected_handling"]


def test_anomaly_free_run_only_records_schema_drift(tiny_clean_run: Run) -> None:
    types = {row["anomaly_type"] for row in tiny_clean_run.truth_rows("anomalies.csv")}
    assert types == {"SCHEMA_DRIFT"}
    assert validate_landing(tiny_clean_run.landing).invalid_total == 0


def test_invalid_records_are_exactly_the_injected_ones(tiny_run: Run, contracts: Contracts) -> None:
    anomalies = tiny_run.truth_rows("anomalies.csv")
    report = validate_landing(tiny_run.landing, contracts)
    for source, prefix in (("billing", "billing/"), ("usage", "product/")):
        injected = sum(
            1
            for row in anomalies
            if row["anomaly_type"] in ("INVALID_JSON", "CONTRACT_VIOLATION")
            and row["file"].startswith(prefix)
        )
        assert report.sources[source].invalid_total == injected, source
    assert report.sources["crm"].invalid_total == 0
    assert report.sources["fx"].invalid_total == 0


def test_contract_violation_ids_fail_validation(tiny_run: Run, contracts: Contracts) -> None:
    violations = {
        row["event_id"]
        for row in tiny_run.truth_rows("anomalies.csv")
        if row["anomaly_type"] == "CONTRACT_VIOLATION"
    }
    found = set()
    for prefix, source in (("billing", "billing"), ("product", "usage")):
        for _, line in tiny_run.lines(prefix):
            reason, record = check_json_line(contracts, source, line.encode())
            if isinstance(record, dict) and record.get("event_id") in violations:
                assert reason is not None and reason.startswith("CONTRACT_VIOLATION")
                found.add(record["event_id"])
    assert found == violations


def test_duplicates_are_identical_copies(tiny_run: Run) -> None:
    copies: dict[str, set[str]] = {}
    counts: Counter[str] = Counter()
    for _, line in tiny_run.lines("billing") + tiny_run.lines("product"):
        try:
            event_id = json.loads(line)["event_id"]
        except (json.JSONDecodeError, KeyError):
            continue
        copies.setdefault(event_id, set()).add(line)
        counts[event_id] += 1
    duplicated = [
        row["event_id"]
        for row in tiny_run.truth_rows("anomalies.csv")
        if row["anomaly_type"] == "DUPLICATE_EVENT"
    ]
    assert duplicated
    for event_id in duplicated:
        assert counts[event_id] >= 2
        assert len(copies[event_id]) == 1, f"{event_id} copies differ"


def test_file_redeliveries_and_late_files(tiny_run: Run) -> None:
    manifest = tiny_run.manifest()
    rows = tiny_run.truth_rows("anomalies.csv")
    path_counts = Counter(entry["path"] for entry in manifest)
    for row in rows:
        if row["anomaly_type"] == "DUPLICATE_FILE":
            assert path_counts[row["file"]] == 2
    first_delivery = {}
    for entry in manifest:
        first_delivery.setdefault(entry["path"], ts(entry["delivered_at"]))
    for row in rows:
        if row["anomaly_type"] != "LATE_FILE" or not row["file"].startswith("billing/"):
            continue
        lines = (tiny_run.landing / row["file"]).read_text(encoding="utf-8").splitlines()
        emitted = []
        for line in lines:
            try:
                emitted.append(ts(json.loads(line)["emitted_at"]))
            except (json.JSONDecodeError, KeyError, ValueError):
                continue
        assert first_delivery[row["file"]] - max(emitted) >= timedelta(days=1)


def test_renamed_redelivery_has_the_content_of_another_file(tiny_run: Run) -> None:
    renamed = [
        r["file"]
        for r in tiny_run.truth_rows("anomalies.csv")
        if r["anomaly_type"] == "RENAMED_REDELIVERY"
    ]
    contents = {
        path.relative_to(tiny_run.landing).as_posix(): path.read_bytes()
        for path in (tiny_run.landing / "billing").rglob("*.jsonl")
    }
    for path in renamed:
        twins = [
            other for other, data in contents.items() if data == contents[path] and other != path
        ]
        assert twins, path


def test_corrections_supersede_with_same_entity_occurrence_and_version(tiny_run: Run) -> None:
    events = []
    for _, line in tiny_run.lines("billing"):
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    by_id = {event["event_id"]: event for event in events if "occurred_at" in event}
    superseded = [
        r["event_id"]
        for r in tiny_run.truth_rows("anomalies.csv")
        if r["anomaly_type"] == "HISTORICAL_CORRECTION"
    ]
    assert superseded
    for event_id in superseded:
        original = by_id[event_id]
        corrections = [e for e in by_id.values() if e.get("supersedes_event_id") == event_id]
        assert len(corrections) == 1
        correction = corrections[0]
        for key in ("entity_id", "occurred_at", "entity_version"):
            assert correction[key] == original[key]
        assert ts(correction["emitted_at"]) - ts(correction["occurred_at"]) >= timedelta(days=5)


def test_manifest_is_ordered_and_counts_records(tiny_run: Run) -> None:
    manifest = tiny_run.manifest()
    stamps = [ts(entry["delivered_at"]) for entry in manifest]
    assert stamps == sorted(stamps)
    files = {
        path.relative_to(tiny_run.landing).as_posix()
        for path in tiny_run.landing.rglob("*")
        if path.is_file() and "_manifests" not in path.parts
    }
    assert {entry["path"] for entry in manifest} == files
    for entry in manifest:
        assert entry["source"] in ("billing", "usage", "crm", "fx")
        assert entry["path"].split("/date=")[1][:10] <= entry["delivered_at"][:10]
        text = (tiny_run.landing / entry["path"]).read_text(encoding="utf-8")
        lines = text.splitlines()
        expected = len(lines) - 1 if entry["path"].endswith(".csv") else len(lines)
        assert entry["records"] == expected


def test_fx_has_no_weekend_files_and_restatements_win_later(tiny_run: Run) -> None:
    published: dict[tuple[str, str], list[tuple[str, str]]] = {}
    for path in sorted((tiny_run.landing / "fx").rglob("*.csv")):
        rate_date = datetime.strptime(path.stem.split("_")[-1], "%Y%m%d").date()
        assert rate_date.weekday() < 5, path
        with path.open(encoding="utf-8", newline="") as handle:
            for row in csv.DictReader(handle):
                published.setdefault((row["currency"], row["rate_date"]), []).append(
                    (row["published_at"], row["rate_to_usd"])
                )
    restated = [values for values in published.values() if len(values) > 1]
    assert restated
    for values in restated:
        assert len({stamp for stamp, _ in values}) == len(values)


def test_schema_v2_starts_at_the_schema_change_date(tiny_run: Run) -> None:
    change = datetime(2025, 3, 1, tzinfo=UTC)
    for _, line in tiny_run.lines("billing"):
        try:
            event = json.loads(line)
            emitted = ts(event["emitted_at"])
        except (json.JSONDecodeError, KeyError, ValueError):
            continue
        assert event.get("schema_version") == (2 if emitted >= change else 1)
        assert ("source_region" in event) == (event.get("schema_version") == 2)
    for path in sorted((tiny_run.landing / "crm").rglob("*.csv")):
        header = path.read_text(encoding="utf-8").splitlines()[0].split(",")
        export_day = datetime.strptime(path.stem.split("_")[-1], "%Y%m%d").date()
        assert ("customer_tier" in header) == (export_day >= date(2025, 3, 1))


def test_crm_exports_are_daily_and_delivered_next_day(tiny_run: Run) -> None:
    files = sorted((tiny_run.landing / "crm").rglob("*.csv"))
    assert len(files) == (tiny_run.config.end - tiny_run.config.start).days + 1
    for path in files:
        export_day = datetime.strptime(path.stem.split("_")[-1], "%Y%m%d").date()
        partition = date.fromisoformat(Path(path).parent.name.removeprefix("date="))
        assert partition == export_day + timedelta(days=1)
