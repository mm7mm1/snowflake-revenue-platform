"""End-to-end local pipeline on the `tiny` profile: generator -> load -> CDC -> dbt -> verify.

Each test states the production failure it rehearses. dbt-dependent tests skip when the dbt
project is absent; generator-dependent tests skip when `srp generate` is unavailable.
"""

from __future__ import annotations

import csv
import json
import re
import shutil
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from pathlib import Path

import duckdb
import pytest

from srp.local.cdc import (
    BILLING_CDC,
    USAGE_CDC,
    export_quarantine,
    read_corrections,
    replay_quarantine,
    retract_event,
    run_cdc,
)
from srp.local.db import connect
from srp.local.errors import PipelineError
from srp.local.loader import load_landing
from srp.local.manifest import BILLING, parse_utc
from srp.local.pipeline import run_dbt, run_generator
from srp.quality.verify import verify_against_truth, verify_golden

pytestmark = pytest.mark.e2e

REPO_ROOT = Path(__file__).resolve().parents[2]
DBT_DIR = REPO_ROOT / "dbt"
# Columns that legitimately differ between two builds of the same data (run metadata).
VOLATILE = re.compile(
    r"(_cdc_|watermark|loaded_at|ingested_at|processed_at|batch_id|invocation|_dbt_|run_at|"
    r"built_at|updated_at)"
)
COMPARED_SCHEMAS = ("core", "marts")


@dataclass(frozen=True)
class Dataset:
    landing: Path
    truth: Path
    manifest: list[dict[str, object]]
    anomalies: list[dict[str, str]]

    def copy_landing(self, target: Path) -> Path:
        shutil.copytree(self.landing, target)
        return target

    def delivered(self, path: str) -> list[datetime]:
        return [parse_utc(str(e["delivered_at"])) for e in self.manifest if e["path"] == path]

    def anomaly_files(self, anomaly_type: str, prefix: str = "billing/") -> list[str]:
        return sorted(
            {
                a["file"]
                for a in self.anomalies
                if a["anomaly_type"] == anomaly_type and a["file"].startswith(prefix)
            }
        )


@pytest.fixture(scope="session")
def tiny(tmp_path_factory, requires_generator) -> Dataset:
    root = tmp_path_factory.mktemp("tiny")
    run_generator(profile="tiny", seed=None, landing=root / "landing", truth=root / "truth")
    manifest_path = root / "landing" / "_manifests" / "deliveries.jsonl"
    manifest = [json.loads(line) for line in manifest_path.read_text().splitlines() if line]
    with (root / "truth" / "anomalies.csv").open(newline="") as handle:
        anomalies = list(csv.DictReader(handle))
    return Dataset(root / "landing", root / "truth", manifest, anomalies)


def ingest(db_path: Path, landing: Path, *, until: datetime | None = None) -> None:
    conn = connect(db_path)
    try:
        load_landing(conn, landing, until=until)
        run_cdc(conn, BILLING_CDC)
        run_cdc(conn, USAGE_CDC)
    finally:
        conn.close()


def build(db_path: Path, **kwargs) -> dict[str, date]:
    """Run `dbt build`; return reprocess_from per incremental daily fact that logged one."""
    completed = run_dbt(
        "build", db_path=db_path, project_dir=DBT_DIR, profiles_dir=DBT_DIR, capture=True, **kwargs
    )
    logged: dict[str, set[date]] = {}
    for model, value in REPROCESS_LOG.findall(completed.stdout or ""):
        logged.setdefault(model, set()).add(date.fromisoformat(value))
    assert all(len(values) == 1 for values in logged.values()), logged
    return {model: values.pop() for model, values in logged.items()}


# Logged by dbt/macros/incremental_reprocess_from.sql once per incremental run of a fact.
REPROCESS_LOG = re.compile(r'incremental_reprocess_from\("[^"]+"\."core"\."(\w+)"\) = (\S+)')
SNAPSHOT = "fct_daily_subscription_snapshot"
USAGE = "fct_daily_account_usage"
LOOKBACK_DAYS = 3  # snapshot_lookback_days and usage_lookback_days in dbt_project.yml
# Change sources of each fact (spec 4.1): (relation, date column, loaded-at column, watermark).
CHANGE_SOURCES = {
    SNAPSHOT: {
        "subscription_events": (
            "staging.stg_billing__subscription_events",
            "occurred_at",
            "_cdc_processed_at",
            "source_watermark",
        ),
        "customers": (
            "staging.stg_billing__customers",
            "occurred_at",
            "_cdc_processed_at",
            "source_watermark",
        ),
        "crm_accounts": (
            "staging.stg_crm__accounts",
            "modified_at",
            "_ingested_at",
            "crm_watermark",
        ),
        "retractions": (
            "(SELECT * FROM ops.event_retractions WHERE source = 'billing_events')",
            "occurred_at",
            "retracted_at",
            "retraction_watermark",
        ),
    },
    USAGE: {
        "usage_events": (
            "staging.stg_product__usage_events",
            "occurred_at",
            "_cdc_processed_at",
            "source_watermark",
        ),
        "customers": (
            "staging.stg_billing__customers",
            "occurred_at",
            "_cdc_processed_at",
            "billing_watermark",
        ),
        "crm_accounts": (
            "staging.stg_crm__accounts",
            "modified_at",
            "_ingested_at",
            "crm_watermark",
        ),
        "billing_retractions": (
            "(SELECT * FROM ops.event_retractions WHERE source = 'billing_events')",
            "occurred_at",
            "retracted_at",
            "billing_retraction_watermark",
        ),
        "retractions": (
            "(SELECT * FROM ops.event_retractions WHERE source = 'product_usage_events')",
            "occurred_at",
            "retracted_at",
            "retraction_watermark",
        ),
    },
}


def _utc(column: str) -> str:
    return f"CAST(timezone('UTC', CAST({column} AS TIMESTAMPTZ)) AS TIMESTAMP)"


StoredKeys = list[tuple[date, str, str]]


def stored_keys(db_path: Path, model: str) -> StoredKeys:
    """(day, customer, customer_key) of a daily fact before the next incremental run."""
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        return conn.execute(
            f"SELECT DISTINCT date_day, customer_id, customer_key FROM core.{model}"
        ).fetchall()
    finally:
        conn.close()


def stale_key_day(db_path: Path, keys: StoredKeys) -> date | None:
    """Earliest of `keys` that the current dim_customer no longer assigns (spec 4.1)."""
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        rows = conn.execute(
            "SELECT customer_id, customer_key, valid_from, valid_to FROM core.dim_customer "
            "WHERE NOT is_unknown_member"
        ).fetchall()
    finally:
        conn.close()
    versions: dict[str, list[tuple[str, datetime, datetime | None]]] = {}
    for customer_id, key, valid_from, valid_to in rows:
        versions.setdefault(customer_id, []).append((key, valid_from, valid_to))
    stale = []
    for day, customer_id, key in keys:
        day_end = datetime.combine(day + timedelta(days=1), datetime.min.time())
        current = [
            k
            for k, valid_from, valid_to in versions.get(customer_id, [])
            if valid_from < day_end and (valid_to is None or valid_to >= day_end)
        ]
        if [key] != (current or ["-1"]):
            stale.append(day)
    return min(stale, default=None)


def stored_state(db_path: Path, model: str) -> dict[str, object] | None:
    """Last stored day and watermarks of a daily fact before the next incremental run."""
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        watermarks = sorted({source[3] for source in CHANGE_SOURCES[model].values()})
        selected = ", ".join(f"max({w})" for w in ["date_day", *watermarks])
        try:
            row = conn.execute(f"SELECT {selected} FROM core.{model}").fetchone()
        except duckdb.CatalogException:
            return None
    finally:
        conn.close()
    assert row is not None
    return dict(zip(["last_day", *watermarks], row, strict=True))


def change_candidates(db_path: Path, model: str, state: dict[str, object]) -> dict[str, date]:
    """Earliest business date of the rows each change source received since `state`.

    The expected reprocess_from of spec 4.1, recomputed from the warehouse rows and not from
    the macro, so a change source missing from dbt/macros/change_sources.sql shows up here.
    """
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        conn.execute("SET TimeZone = 'UTC'")
        candidates: dict[str, date] = {}
        for name, (relation, date_column, loaded_column, watermark) in CHANGE_SOURCES[
            model
        ].items():
            found = conn.execute(
                f"SELECT min(CAST({_utc(date_column)} AS DATE)) FROM {relation} AS r "
                f"WHERE {_utc(loaded_column)} > coalesce(?, TIMESTAMP '1900-01-01')",
                [state[watermark]],
            ).fetchone()
            if found and found[0] is not None:
                candidates[name] = found[0]
        as_of = conn.execute(
            f"SELECT max(CAST({_utc('occurred_at')} AS DATE)) FROM clean.billing_events"
        ).fetchone()
    finally:
        conn.close()
    last_day = state["last_day"]
    assert isinstance(last_day, date) and as_of is not None
    candidates["day_after_last_stored_day"] = last_day + timedelta(days=1)
    candidates["lookback"] = as_of[0] - timedelta(days=LOOKBACK_DAYS)
    return candidates


def build_and_check_reprocess_from(db_path: Path, **kwargs) -> dict[str, dict[str, date]]:
    """Incremental build that must start each daily fact at its earliest changed date.

    Returns the change candidates per fact; a fact built from empty logs nothing.
    """
    states = {model: stored_state(db_path, model) for model in (SNAPSHOT, USAGE)}
    keys = {model: stored_keys(db_path, model) for model, state in states.items() if state}
    logged = build(db_path, **kwargs)
    result: dict[str, dict[str, date]] = {}
    for model, state in states.items():
        if state is None or state["last_day"] is None:
            assert model not in logged, f"{model} logged reprocess_from on a full build"
            continue
        as_of_var = kwargs.get("dbt_vars", {}).get("as_of_date")
        candidates = change_candidates(db_path, model, state)
        stale_day = stale_key_day(db_path, keys[model])
        if stale_day is not None:
            candidates["stale_customer_key"] = stale_day
        if as_of_var:
            candidates["lookback"] = date.fromisoformat(as_of_var) - timedelta(days=LOOKBACK_DAYS)
        assert logged.get(model) == min(candidates.values()), (model, logged, candidates)
        result[model] = candidates
    return result


def assert_matches_truth(db_path: Path, truth: Path) -> None:
    report = verify_against_truth(db_path, truth)
    assert report.ok, report.render()


def mart_snapshot(db_path: Path) -> dict[str, list[tuple]]:
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        tables = conn.execute(
            "SELECT table_schema, table_name FROM information_schema.tables "
            "WHERE table_type = 'BASE TABLE' AND table_schema IN ('core', 'marts') "
            "ORDER BY 1, 2"
        ).fetchall()
        snapshot: dict[str, list[tuple]] = {}
        for schema, table in tables:
            columns = [
                r[0]
                for r in conn.execute(f'DESCRIBE "{schema}"."{table}"').fetchall()
                if not VOLATILE.search(r[0])
            ]
            select = ", ".join(f'"{c}"' for c in columns)
            rows = conn.execute(f'SELECT {select} FROM "{schema}"."{table}"').fetchall()
            snapshot[f"{schema}.{table}"] = sorted(rows, key=repr)
        return snapshot
    finally:
        conn.close()


def assert_same_marts(actual: Path, expected: Path) -> None:
    left, right = mart_snapshot(actual), mart_snapshot(expected)
    assert sorted(left) == sorted(right)
    assert left, "no core/marts tables found"
    different = [name for name in left if left[name] != right[name]]
    assert not different, f"tables differ from the full build: {different}"


def cutoffs(dataset: Dataset, fractions: tuple[float, ...]) -> list[datetime]:
    stamps = sorted(parse_utc(str(e["delivered_at"])) for e in dataset.manifest)
    return [stamps[int(len(stamps) * f)] for f in fractions]


@pytest.fixture(scope="session")
def full_ingest(tiny: Dataset, tmp_path_factory) -> Path:
    """All deliveries loaded and CDC'd once; no dbt (RAW/CLEAN/QUARANTINE assertions)."""
    db = tmp_path_factory.mktemp("ingest") / "warehouse.duckdb"
    ingest(db, tiny.landing)
    return db


@pytest.fixture(scope="session")
def full_build(full_ingest: Path, requires_dbt, tmp_path_factory) -> Path:
    db = tmp_path_factory.mktemp("full") / "warehouse.duckdb"
    shutil.copy(full_ingest, db)
    build(db)
    return db


# --- happy path ---------------------------------------------------------------------------


def test_full_pipeline_matches_truth(full_build: Path, tiny: Dataset) -> None:
    assert_matches_truth(full_build, tiny.truth)


def test_incremental_cutoffs_equal_full_build_and_truth(tiny, full_build, tmp_path) -> None:
    db = tmp_path / "incremental.duckdb"
    for until in [*cutoffs(tiny, (0.33, 0.66)), None]:
        ingest(db, tiny.landing, until=until)
        build_and_check_reprocess_from(db)
    assert_same_marts(db, full_build)
    assert_matches_truth(db, tiny.truth)


def _golden_landing() -> Path | None:
    golden = REPO_ROOT / "tests" / "golden"
    for candidate in (golden / "landing", golden):
        if (candidate / "_manifests").is_dir() or (candidate / "billing").is_dir():
            return candidate
    return None


def test_golden_scenarios_match_expected(requires_dbt, tmp_path) -> None:
    golden = REPO_ROOT / "tests" / "golden"
    landing = _golden_landing()
    if landing is None or not list(golden.glob("expected_*.csv")):
        pytest.skip("tests/golden has no landing files or expected_*.csv yet")
    db = tmp_path / "golden.duckdb"
    ingest(db, landing)
    build(db)
    report = verify_golden(db, golden)
    assert report.ok, report.render()


# --- controlled failure scenarios -----------------------------------------------------------


def test_missing_source_file_is_detected_and_recovers(tiny, requires_dbt, tmp_path) -> None:
    """Scenario 1: a delivered billing file is missing from the landing zone."""
    landing = tiny.copy_landing(tmp_path / "landing")
    # The billing file (not itself an anomaly) with the most subscription, invoice and payment
    # events certainly carries data the truth depends on; price-only files do not.
    anomaly_files = {a["file"] for a in tiny.anomalies}
    relevant = ("subscription.", "invoice.", "payment.")

    def weight(path: str) -> int:
        lines = (tiny.landing / path).read_text().splitlines()
        return sum(1 for line in lines if json.loads(line)["event_type"].startswith(relevant))

    candidates = {
        str(e["path"])
        for e in tiny.manifest
        if str(e["path"]).startswith("billing/") and e["path"] not in anomaly_files
    }
    missing = max(sorted(candidates), key=weight)
    stash = tmp_path / "stash.jsonl"
    shutil.move(landing / missing, stash)
    db = tmp_path / "w.duckdb"

    conn = connect(db)
    batch = load_landing(conn, landing, sources=[BILLING]).batches[0]
    conn.close()
    assert batch.status == "PARTIAL"
    assert batch.error_class == "SOURCE_MISSING"
    ingest(db, landing)
    # Detected either by a dbt data test (build fails) or by the truth comparison.
    try:
        build(db)
    except PipelineError as exc:
        assert "TRANSFORM_FAILED" in str(exc)
    else:
        assert not verify_against_truth(db, tiny.truth).ok, "missing data must not verify"

    shutil.move(stash, landing / missing)
    ingest(db, landing)
    build(db)
    assert_matches_truth(db, tiny.truth)


def test_duplicate_billing_events_are_deduplicated(full_ingest: Path, tiny: Dataset) -> None:
    """Scenario 2: at-least-once delivery, duplicate events and re-delivered files."""
    duplicates = {a["event_id"] for a in tiny.anomalies if a["anomaly_type"] == "DUPLICATE_EVENT"}
    assert duplicates, "generator injected no DUPLICATE_EVENT anomalies"
    conn = duckdb.connect(str(full_ingest), read_only=True)
    try:
        counts = conn.execute(
            "SELECT event_id, count(*) FROM clean.billing_events GROUP BY 1 HAVING count(*) > 1"
        ).fetchall()
        assert counts == []
        present = {
            r[0] for r in conn.execute("SELECT event_id FROM clean.billing_events").fetchall()
        } | {
            r[0] for r in conn.execute("SELECT event_id FROM clean.product_usage_events").fetchall()
        }
        assert duplicates <= present
        duplicates_seen = conn.execute("SELECT sum(rows_duplicate) FROM ops.cdc_runs").fetchone()[0]
        assert duplicates_seen >= len(duplicates)
        skipped = conn.execute(
            "SELECT count(*) FROM ops.file_load_audit WHERE status = 'SKIPPED_ALREADY_LOADED'"
        ).fetchone()[0]
        expected_skips = len(
            {a["file"] for a in tiny.anomalies if a["anomaly_type"] == "DUPLICATE_FILE"}
        )
        assert skipped >= expected_skips
    finally:
        conn.close()


def test_corrupted_file_is_isolated(tiny, requires_dbt, tmp_path) -> None:
    """Scenario 3: a structurally corrupt file (invalid UTF-8) among good files."""
    landing = tiny.copy_landing(tmp_path / "landing")
    bad = "billing/events/date=2025-06-02/billing_events_20250602T000000Z_999.jsonl"
    (landing / bad).parent.mkdir(parents=True, exist_ok=True)
    (landing / bad).write_bytes(b'{"event_id": "evt_corrupt", "name": "\xc3\x28"}\n')
    manifest = landing / "_manifests" / "deliveries.jsonl"
    entry = {"path": bad, "delivered_at": "2025-06-02T00:30:00Z", "source": "billing", "records": 1}
    lines = manifest.read_text().splitlines()
    manifest.write_text("\n".join([*lines, json.dumps(entry)]) + "\n")
    db = tmp_path / "w.duckdb"

    conn = connect(db)
    batch = load_landing(conn, landing, sources=[BILLING]).batches[0]
    conn.close()
    failed = [f for f in batch.files if f.status == "LOAD_FAILED"]
    assert batch.status == "PARTIAL"
    assert [f.path for f in failed] == [bad]
    ingest(db, landing)
    build(db)
    assert_matches_truth(db, tiny.truth)


def test_invalid_json_lines_are_quarantined(full_ingest: Path, tiny: Dataset) -> None:
    """Scenario 3b: truncated lines inside otherwise good files."""
    injected = [a for a in tiny.anomalies if a["anomaly_type"] == "INVALID_JSON"]
    assert injected
    conn = duckdb.connect(str(full_ingest), read_only=True)
    try:
        quarantined = conn.execute(
            "SELECT count(*) FROM (SELECT * FROM quarantine.billing_events_rejected UNION ALL "
            "SELECT * FROM quarantine.product_usage_events_rejected) "
            "WHERE error_code = 'INVALID_JSON'"
        ).fetchone()[0]
    finally:
        conn.close()
    assert quarantined == len(injected)


def _late_subscription_file(dataset: Dataset) -> tuple[datetime, date]:
    """Delivery time and earliest subscription date of the late file with the largest lag."""
    best: tuple[timedelta, datetime, date] | None = None
    for path in dataset.anomaly_files("LATE_FILE"):
        events = []
        for line in (dataset.landing / path).read_text().splitlines():
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                continue
        days = [
            parse_utc(e["occurred_at"]).date() for e in events if e["entity_type"] == "subscription"
        ]
        if not days:
            continue
        delivered = min(dataset.delivered(path))
        lag = delivered - datetime.combine(min(days), datetime.min.time(), delivered.tzinfo)
        if best is None or lag > best[0]:
            best = (lag, delivered, min(days))
    assert best is not None, "no late billing file with subscription events"
    return best[1], best[2]


def test_late_subscription_changes_and_corrections(tiny, full_build, tmp_path) -> None:
    """Scenarios 4 and 7: late files and historical corrections arrive after a dbt build."""
    late = tiny.anomaly_files("LATE_FILE") + tiny.anomaly_files("HISTORICAL_CORRECTION")
    assert late, "generator injected no late billing files or corrections"
    delivered, late_day = _late_subscription_file(tiny)
    db = tmp_path / "w.duckdb"
    ingest(db, tiny.landing, until=delivered - timedelta(seconds=1))
    build(db)
    ingest(db, tiny.landing, until=delivered)
    candidates = build_and_check_reprocess_from(db)[SNAPSHOT]
    # The late subscription change alone decides the date: dropping that change source from
    # dbt/macros/change_sources.sql makes the logged date later and fails the check above.
    others = [day for name, day in candidates.items() if name != "subscription_events"]
    assert candidates["subscription_events"] == late_day < min(others), candidates
    ingest(db, tiny.landing)
    build_and_check_reprocess_from(db)
    assert_same_marts(db, full_build)
    assert_matches_truth(db, tiny.truth)
    conn = duckdb.connect(str(db), read_only=True)
    try:
        superseded = conn.execute(
            "SELECT count(*) FROM clean.billing_events WHERE event_id IN "
            "(SELECT supersedes_event_id FROM clean.billing_events)"
        ).fetchone()[0]
    finally:
        conn.close()
    corrections = [a for a in tiny.anomalies if a["anomaly_type"] == "HISTORICAL_CORRECTION"]
    assert superseded >= (1 if corrections else 0)


def test_failed_transformation_keeps_downstream_marts(full_build, tmp_path) -> None:
    """Scenario 5: one intermediate model fails on demand; downstream marts keep content."""
    if not any(
        "simulate_failure_model" in p.read_text() for p in (DBT_DIR / "macros").rglob("*.sql")
    ):
        pytest.skip(
            "dbt project has no `simulate_failure_model` var guard; the test needs a model "
            "that raises when var('simulate_failure_model') names it"
        )
    db = tmp_path / "w.duckdb"
    shutil.copy(full_build, db)
    before = mart_snapshot(db)
    with pytest.raises(PipelineError, match="TRANSFORM_FAILED"):
        build(db, dbt_vars={"simulate_failure_model": "int_mrr_movements"})
    after = mart_snapshot(db)
    for name in ("marts.mart_mrr_movements", "marts.mart_mrr_monthly"):
        assert after[name] == before[name], name


def test_bad_fx_value_fails_transformation_and_keeps_marts(tiny, full_build, tmp_path) -> None:
    """Scenario 5b: a malformed rate passes the VARCHAR landing and breaks the FX models.

    dbt skips everything downstream of the failure, so the marts keep the last good build;
    the operator removes the bad file's RAW rows and the next build is correct again.
    """
    landing = tiny.copy_landing(tmp_path / "landing")
    bad = "fx/rates/date=2025-12-27/fx_rates_20251227.csv"
    assert not (landing / bad).exists()
    (landing / bad).parent.mkdir(parents=True, exist_ok=True)
    (landing / bad).write_text(
        "rate_date,currency,rate_to_usd,published_at\n2025-12-26,EUR,n/a,2025-12-27T10:00:00Z\n"
    )
    manifest = landing / "_manifests" / "deliveries.jsonl"
    entry = {"path": bad, "delivered_at": "2025-12-27T10:30:00Z", "source": "fx", "records": 1}
    manifest.write_text(manifest.read_text() + json.dumps(entry) + "\n")
    db = tmp_path / "w.duckdb"
    shutil.copy(full_build, db)
    before = mart_snapshot(db)

    ingest(db, landing)
    with pytest.raises(PipelineError, match="TRANSFORM_FAILED"):
        build(db)
    after = mart_snapshot(db)
    assert (
        after["marts.mart_revenue_summary_monthly"] == before["marts.mart_revenue_summary_monthly"]
    )

    conn = connect(db)
    conn.execute("DELETE FROM raw.fx_rates WHERE _source_file = ?", [bad])
    conn.close()
    build(db)
    assert_matches_truth(db, tiny.truth)


def test_unexpected_schema_changes_are_absorbed(full_ingest: Path, tiny: Dataset) -> None:
    """Scenario 6: CRM column added mid-window, billing schema_version 2 fields."""
    conn = duckdb.connect(str(full_ingest), read_only=True)
    try:
        evolved = conn.execute(
            "SELECT column_name FROM ops.schema_evolution_log WHERE table_name = 'raw.crm_accounts'"
        ).fetchall()
        versions = conn.execute(
            "SELECT DISTINCT schema_version FROM clean.billing_events ORDER BY 1"
        ).fetchall()
    finally:
        conn.close()
    if any(a["anomaly_type"] == "SCHEMA_DRIFT" for a in tiny.anomalies):
        assert evolved == [("customer_tier",)]
        assert versions == [(1,), (2,)]


def test_interrupted_incremental_processing_recovers(tiny, full_build, tmp_path) -> None:
    """Scenario 8: load and CDC crash mid-batch during an incremental run, then retry."""
    db = tmp_path / "w.duckdb"
    ingest(db, tiny.landing, until=cutoffs(tiny, (0.5,))[0])
    build(db)
    conn = connect(db)
    try:
        with pytest.raises(PipelineError, match="LOAD_FAILED"):
            load_landing(conn, tiny.landing, sources=[BILLING], fail_after_files=2)
        load_landing(conn, tiny.landing)
        for fault in ("after_merge", "before_commit"):
            with pytest.raises(PipelineError, match="CDC_FAILED"):
                run_cdc(conn, BILLING_CDC, fail_at=fault)
        run_cdc(conn, BILLING_CDC)
        run_cdc(conn, USAGE_CDC)
    finally:
        conn.close()
    build(db)
    assert_same_marts(db, full_build)
    assert_matches_truth(db, tiny.truth)


def test_invalid_business_data_is_quarantined(full_ingest: Path, tiny: Dataset) -> None:
    """Scenario 9: contract violations (negative quantity, unknown currency, ...)."""
    injected = {a["event_id"] for a in tiny.anomalies if a["anomaly_type"] == "CONTRACT_VIOLATION"}
    assert injected
    conn = duckdb.connect(str(full_ingest), read_only=True)
    try:
        rejected = {
            r[0]
            for r in conn.execute(
                "SELECT event_id FROM quarantine.billing_events_rejected "
                "WHERE error_code = 'CONTRACT_VIOLATION' UNION SELECT event_id "
                "FROM quarantine.product_usage_events_rejected "
                "WHERE error_code = 'CONTRACT_VIOLATION'"
            ).fetchall()
        }
        leaked = conn.execute(
            "SELECT count(*) FROM clean.billing_events WHERE list_contains(?, event_id)",
            [sorted(injected)],
        ).fetchone()[0]
    finally:
        conn.close()
    assert injected <= rejected
    assert leaked == 0


@pytest.mark.skip(
    reason="Failed deployments (scenario 10) need a Snowflake account; see the deployment "
    "runbook in docs/runbooks/ and .github/workflows/deploy-snowflake.yml"
)
def test_failed_deployment_is_rolled_back() -> None:
    """Scenario 10: not locally meaningful."""


def test_streamlit_app_renders_without_errors(full_build: Path, monkeypatch) -> None:
    """The demo app renders every tab from a freshly built local warehouse."""
    testing = pytest.importorskip("streamlit.testing.v1")

    monkeypatch.setenv("SRP_DUCKDB_PATH", str(full_build))
    app_file = Path(__file__).resolve().parents[2] / "app" / "streamlit_app.py"
    app = testing.AppTest.from_file(str(app_file), default_timeout=120).run()
    assert not app.exception
    assert not app.error
    assert "Closing MRR" in [m.label for m in app.metric]
    assert len(app.tabs) == 4


# --- incremental semantics, replay and retraction (review H1-H4, M2, M5) --------------------

GOLDEN_LANDING = REPO_ROOT / "tests" / "golden" / "landing"
# The golden window ends 2024-08-31; a fixed as_of keeps trailing days that can become empty.
GOLDEN_AS_OF = {"as_of_date": "2024-08-31"}


def golden_copy(target: Path) -> Path:
    shutil.copytree(GOLDEN_LANDING, target)
    return target


def deliver(landing: Path, path: str, lines: list[str], delivered_at: str, source: str) -> None:
    (landing / path).parent.mkdir(parents=True, exist_ok=True)
    (landing / path).write_text("".join(line + "\n" for line in lines))
    entry = {"path": path, "delivered_at": delivered_at, "source": source, "records": len(lines)}
    with (landing / "_manifests" / "deliveries.jsonl").open("a") as manifest:
        manifest.write(json.dumps(entry) + "\n")


def full_refresh_copy(db: Path, target: Path, **kwargs) -> Path:
    shutil.copy(db, target)
    run_dbt(
        "build",
        db_path=target,
        project_dir=DBT_DIR,
        profiles_dir=DBT_DIR,
        capture=True,
        full_refresh=True,
        **kwargs,
    )
    return target


def query(db: Path, sql: str, params: list[object] | None = None) -> list[tuple]:
    conn = duckdb.connect(str(db), read_only=True)
    try:
        conn.execute("SET TimeZone = 'UTC'")
        return conn.execute(sql, params or []).fetchall()
    finally:
        conn.close()


def test_late_cancellation_empties_trailing_days(requires_dbt, tmp_path) -> None:
    """H1/H2: recomputed days that lose every row disappear, exactly as in a full refresh."""
    landing = golden_copy(tmp_path / "landing")
    db = tmp_path / "w.duckdb"
    ingest(db, landing)
    build(db, dbt_vars=GOLDEN_AS_OF)
    canceled_at = "2024-08-20T09:00:00Z"
    latest = query(
        db,
        "SELECT arg_max(CAST(payload AS VARCHAR), entity_version) FROM clean.billing_events "
        "WHERE entity_type = 'subscription' GROUP BY entity_id ORDER BY entity_id",
    )
    cancellations = []
    for (payload,) in latest:
        event = json.loads(payload)
        obj = event["data"]["object"]
        if obj["status"] == "canceled":
            continue
        obj.update(
            status="canceled",
            canceled_at=canceled_at,
            ended_at=canceled_at,
            cancel_at_period_end=False,
            cancellation_reason="customer_request",
        )
        event.update(
            event_id=f"evt_latecancel{len(cancellations) + 1}",
            event_type="subscription.canceled",
            occurred_at=canceled_at,
            emitted_at=canceled_at,
            entity_version=event["entity_version"] + 1,
            supersedes_event_id=None,
        )
        cancellations.append(json.dumps(event))
    assert len(cancellations) >= 2
    stored_after_cancel = (
        "SELECT count(*) FROM core.fct_daily_subscription_snapshot WHERE date_day > ?"
    )
    assert query(db, stored_after_cancel, [date(2024, 8, 20)])[0][0] > 0
    deliver(
        landing,
        "billing/events/date=2024-08-31/billing_events_20240831T001000Z_000.jsonl",
        cancellations,
        "2024-08-31T00:10:00Z",
        "billing",
    )
    ingest(db, landing)
    assert query(
        db, "SELECT count(*) FROM clean.billing_events WHERE event_id LIKE 'evt_latecancel%'"
    )[0][0] == len(cancellations)

    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert min(candidates[SNAPSHOT].values()) == date(2024, 8, 20)
    assert query(db, stored_after_cancel, [date(2024, 8, 20)]) == [(0,)]
    reference = full_refresh_copy(db, tmp_path / "reference.duckdb", dbt_vars=GOLDEN_AS_OF)
    assert_same_marts(db, reference)


def test_retraction_reprocesses_and_matches_full_refresh(requires_dbt, tmp_path) -> None:
    """H4: a retracted CLEAN event leaves CLEAN, and both daily facts recompute its day."""
    db = tmp_path / "w.duckdb"
    ingest(db, GOLDEN_LANDING)
    build(db, dbt_vars=GOLDEN_AS_OF)
    usage_event = "use_g000000000000003"  # the only usage of cus_g00003 on 2024-08-20
    usage_row = (
        "SELECT count(*) FROM core.fct_daily_account_usage "
        "WHERE customer_id = 'cus_g00003' AND date_day = DATE '2024-08-20'"
    )
    assert query(db, usage_row) == [(1,)]
    billing_event, occurred_at = query(
        db,
        "SELECT event_id, occurred_at FROM clean.billing_events WHERE entity_id = 'sub_g01001' "
        "ORDER BY occurred_at DESC, event_id DESC LIMIT 1",
    )[0]
    conn = connect(db)
    try:
        retract_event(
            conn, BILLING_CDC, billing_event, reason="test: sent in error", retracted_by="e2e"
        )
        retract_event(conn, USAGE_CDC, usage_event, reason="test: bot", retracted_by="e2e")
    finally:
        conn.close()

    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert min(candidates[SNAPSHOT].values()) == occurred_at.date()
    assert candidates[USAGE]["retractions"] == date(2024, 8, 20)
    # Every billing retraction is a change source of the usage fact too (customer_key).
    assert candidates[USAGE]["billing_retractions"] == occurred_at.date()
    assert query(db, usage_row) == [(0,)]
    reference = full_refresh_copy(db, tmp_path / "reference.duckdb", dbt_vars=GOLDEN_AS_OF)
    assert_same_marts(db, reference)


def _genuine_subscription_line(dataset: Dataset) -> tuple[str, int, str]:
    """(file, 1-based line, line) of an active subscription.created delivered exactly once."""
    anomaly_events = {a["event_id"] for a in dataset.anomalies}
    anomaly_files = {a["file"] for a in dataset.anomalies}
    seen: dict[str, int] = {}
    found: list[tuple[str, int, str]] = []
    for path in sorted({str(e["path"]) for e in dataset.manifest}):
        if not path.startswith("billing/"):
            continue
        for number, line in enumerate((dataset.landing / path).read_text().splitlines(), 1):
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            seen[event["event_id"]] = seen.get(event["event_id"], 0) + 1
            if (
                event["event_type"] == "subscription.created"
                and event["data"]["object"]["status"] == "active"
                and event["event_id"] not in anomaly_events
                and path not in anomaly_files
            ):
                found.append((path, number, line))
    once = [f for f in found if seen[json.loads(f[2])["event_id"]] == 1]
    assert once, "no genuine subscription.created delivered once"
    return once[0]


def test_replay_of_a_corrected_event_restores_truth(tiny, full_build, tmp_path) -> None:
    """H3/M5: a genuine event is quarantined, marts diverge, the corrected line is replayed."""
    landing = tiny.copy_landing(tmp_path / "landing")
    path, number, original = _genuine_subscription_line(tiny)
    lines = (landing / path).read_text().splitlines()
    corrupted = json.loads(original)
    corrupted["data"]["object"]["items"][0]["quantity"] = 0
    lines[number - 1] = json.dumps(corrupted)
    (landing / path).write_text("".join(line + "\n" for line in lines))
    db = tmp_path / "w.duckdb"
    ingest(db, landing)
    try:
        build(db)
    except PipelineError as exc:
        assert "TRANSFORM_FAILED" in str(exc)
    else:
        assert not verify_against_truth(db, tiny.truth).ok, "a lost event must not verify"

    export = tmp_path / "quarantine.jsonl"
    conn = connect(db)
    try:
        export_quarantine(conn, BILLING_CDC, export)
        entries = [json.loads(line) for line in export.read_text().splitlines()]
        entry = next(e for e in entries if e["event_id"] == corrupted["event_id"])
        assert (entry["source_file"], entry["source_file_row_number"]) == (path, number)
        entry["raw_line"] = original
        export.write_text(json.dumps(entry) + "\n")
        result = replay_quarantine(conn, BILLING_CDC, read_corrections(export))
        assert result.replayed == 1
        cdc = run_cdc(conn, BILLING_CDC)
        assert cdc.rows_inserted == 1
    finally:
        conn.close()
    build(db)
    assert_matches_truth(db, tiny.truth)
    assert_same_marts(db, full_build)


def test_force_reload_keeps_dbt_green(full_build, tiny, tmp_path) -> None:
    """H3: FORCE re-reads every file into a new batch; identity-keyed accounting stays green."""
    db = tmp_path / "w.duckdb"
    shutil.copy(full_build, db)
    conn = connect(db)
    try:
        load_landing(conn, tiny.landing, force=True)
        billing = run_cdc(conn, BILLING_CDC)
        run_cdc(conn, USAGE_CDC)
    finally:
        conn.close()
    assert billing.rows_inserted == 0
    build(db)
    assert_same_marts(db, full_build)
    assert_matches_truth(db, tiny.truth)


def test_historical_as_of_date_builds(full_ingest, tiny, tmp_path) -> None:
    """M2: one as_of_date bounds every fact; a mid-window rebuild passes all dbt tests."""
    as_of = parse_utc(str(tiny.manifest[len(tiny.manifest) // 2]["delivered_at"])).date()
    db = tmp_path / "w.duckdb"
    shutil.copy(full_ingest, db)
    build(db, dbt_vars={"as_of_date": as_of.isoformat()})
    for table, column in (
        ("core.fct_invoices", "invoice_date"),
        ("core.fct_payments", "attempted_at"),
        ("core.fct_daily_subscription_snapshot", "date_day"),
        ("marts.mart_mrr_monthly", "month_start"),
    ):
        latest = query(db, f"SELECT max(CAST({column} AS DATE)) FROM {table}")[0][0]
        assert latest is not None and latest <= as_of, (table, latest, as_of)
