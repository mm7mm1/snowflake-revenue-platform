"""Daily facts follow customer history changes: retraction, updates, late CRM links.

The daily facts store the point-in-time `customer_key` of dim_customer. Everything that
rewrites customer history must therefore recompute the affected days, or the incremental
table keeps keys that a full refresh would not produce. First reported by an external
review for retracted customer events (docs/data-model.md, "Incremental models").
"""

from __future__ import annotations

import json
from datetime import date
from pathlib import Path

import duckdb
import pytest
from test_e2e_pipeline import (
    BILLING_CDC,
    GOLDEN_AS_OF,
    GOLDEN_LANDING,
    SNAPSHOT,
    USAGE,
    assert_same_marts,
    build,
    build_and_check_reprocess_from,
    connect,
    deliver,
    full_refresh_copy,
    golden_copy,
    ingest,
    query,
    retract_event,
)

pytestmark = [pytest.mark.e2e, pytest.mark.usefixtures("requires_dbt")]

CUSTOMER = "cus_g00003"
CRM_ACCOUNT = "ACC-G00003"
USAGE_DAY = date(2024, 8, 20)  # the only usage day of CUSTOMER in the golden dataset
UNKNOWN_KEY = "-1"
CRM_HEADER = (
    "account_id,account_name,billing_customer_id,segment,industry,country_code,region,"
    "owner_email,employee_band,is_deleted,modified_at"
)


def usage_key(db: Path) -> str:
    rows = query(
        db,
        "SELECT customer_key FROM core.fct_daily_account_usage "
        "WHERE customer_id = ? AND date_day = ?",
        [CUSTOMER, USAGE_DAY],
    )
    assert len(rows) == 1
    return str(rows[0][0])


def latest_event(db: Path, entity_type: str, entity_id: str | None = None) -> dict:
    """Payload of the latest CLEAN event of one entity (or of the first entity of the type)."""
    found = query(
        db,
        "SELECT CAST(payload AS VARCHAR) FROM clean.billing_events "
        "WHERE entity_type = ? AND entity_id = coalesce(?, entity_id) "
        "ORDER BY entity_id, entity_version DESC LIMIT 1",
        [entity_type, entity_id],
    )
    event: dict = json.loads(found[0][0])
    return event


def retract(db: Path, event_id: str) -> None:
    conn = connect(db)
    try:
        retract_event(conn, BILLING_CDC, event_id, reason="regression test", retracted_by="qa")
    finally:
        conn.close()


def assert_equals_full_refresh(db: Path, tmp_path: Path) -> None:
    reference = full_refresh_copy(db, tmp_path / "reference.duckdb", dbt_vars=GOLDEN_AS_OF)
    assert_same_marts(db, reference)


@pytest.fixture(scope="module")
def golden_build(tmp_path_factory: pytest.TempPathFactory, requires_dbt: None) -> Path:
    db = tmp_path_factory.mktemp("golden") / "warehouse.duckdb"
    ingest(db, GOLDEN_LANDING)
    build(db, dbt_vars=GOLDEN_AS_OF)
    return db


@pytest.fixture
def db(golden_build: Path, tmp_path: Path) -> Path:
    target = tmp_path / "w.duckdb"
    target.write_bytes(golden_build.read_bytes())
    return target


def test_retracted_customer_event_moves_usage_key(db: Path, tmp_path: Path) -> None:
    """The reviewer's case: the customer's only billing event is retracted."""
    assert usage_key(db) != UNKNOWN_KEY
    retract(db, latest_event(db, "customer", CUSTOMER)["event_id"])

    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert candidates[USAGE]["billing_retractions"] == date(2024, 1, 5)
    assert "retractions" not in candidates[USAGE], "no usage event was retracted"
    assert usage_key(db) == UNKNOWN_KEY
    assert_equals_full_refresh(db, tmp_path)

    # The billing retraction watermark was stored: the next run does not go back again.
    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert "billing_retractions" not in candidates[USAGE]


def test_late_customer_update_and_its_retraction(db: Path, tmp_path: Path) -> None:
    """A back-dated customer.updated adds an SCD2 version; retracting it removes it again."""
    landing = golden_copy(tmp_path / "landing")
    original_key = usage_key(db)
    event = latest_event(db, "customer", CUSTOMER)
    event.update(
        event_id="evt_lateupdate",
        event_type="customer.updated",
        occurred_at="2024-08-15T08:00:00Z",
        emitted_at="2024-08-31T00:00:00Z",
        entity_version=event["entity_version"] + 1,
        supersedes_event_id=None,
    )
    event["data"]["object"]["name"] = "Renamed Customer"
    path = "billing/events/date=2024-08-31/billing_events_20240831T001000Z_000.jsonl"
    deliver(landing, path, [json.dumps(event)], "2024-08-31T00:10:00Z", "billing")
    ingest(db, landing)

    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert candidates[USAGE]["customers"] == date(2024, 8, 15)
    assert usage_key(db) not in (original_key, UNKNOWN_KEY)
    assert_equals_full_refresh(db, tmp_path)

    retract(db, "evt_lateupdate")
    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert candidates[USAGE]["billing_retractions"] == date(2024, 8, 15)
    assert usage_key(db) == original_key
    assert_equals_full_refresh(db, tmp_path)


def test_late_crm_link_rewrites_earlier_versions(tmp_path: Path) -> None:
    """A CRM row can change days before its own date, which no watermark can express.

    The account exists since March without naming the customer. The row that finally links it
    is dated August, but it makes the March version part of the customer's history, so keys
    from March on are stale in both facts.
    """
    landing = golden_copy(tmp_path / "landing")
    for path in landing.rglob("*.csv"):
        path.write_text(path.read_text().replace(CUSTOMER, ""))
    for path in (landing / "billing").rglob("*.jsonl"):
        path.write_text(path.read_text().replace(f'"{CRM_ACCOUNT}"', "null"))

    def crm_row(billing_customer_id: str, modified_at: str) -> list[str]:
        return [
            CRM_HEADER,
            f"{CRM_ACCOUNT},Golden Scenario 03,{billing_customer_id},MID_MARKET,Software,US,NA,"
            f"account.owner01@example.com,11-50,false,{modified_at}",
        ]

    unlinked = crm_row("", "2024-03-01T00:00:00Z")
    file = "crm/accounts/date=2024-03-02/crm_accounts_20240302.csv"
    deliver(landing, file, unlinked, "2024-03-02T10:00:00Z", "crm")
    db = tmp_path / "w.duckdb"
    ingest(db, landing)
    build(db, dbt_vars=GOLDEN_AS_OF)
    original_key = usage_key(db)

    linked = crm_row(CUSTOMER, "2024-08-28T00:00:00Z")
    file = "crm/accounts/date=2024-08-29/crm_accounts_20240829.csv"
    deliver(landing, file, linked, "2024-08-29T10:00:00Z", "crm")
    ingest(db, landing)
    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert candidates[SNAPSHOT]["crm_accounts"] == date(2024, 8, 28)
    assert candidates[SNAPSHOT]["stale_customer_key"] == date(2024, 3, 1)
    assert candidates[USAGE]["stale_customer_key"] == USAGE_DAY
    assert usage_key(db) != original_key
    assert_equals_full_refresh(db, tmp_path)


def test_unrelated_billing_events_keep_usage(db: Path, tmp_path: Path) -> None:
    """An old-dated invoice event does not reprocess usage; its retraction changes no row."""
    landing = golden_copy(tmp_path / "landing")
    usage_rows = "SELECT * EXCLUDE (source_watermark, billing_watermark, crm_watermark, "
    usage_rows += "retraction_watermark, billing_retraction_watermark) "
    usage_rows += "FROM core.fct_daily_account_usage ORDER BY date_day, customer_id"
    before = query(db, usage_rows)
    event = latest_event(db, "invoice")
    event.update(
        event_id="evt_unrelated",
        entity_version=event["entity_version"] + 1,
        supersedes_event_id=None,
    )
    path = "billing/events/date=2024-08-31/billing_events_20240831T001000Z_000.jsonl"
    deliver(landing, path, [json.dumps(event)], "2024-08-31T00:10:00Z", "billing")
    ingest(db, landing)

    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert set(candidates[USAGE]) == {"day_after_last_stored_day", "lookback"}
    assert query(db, usage_rows) == before

    # ops.event_retractions does not say which entity was retracted: the range widens, and
    # recomputing it yields the same rows.
    retract(db, "evt_unrelated")
    candidates = build_and_check_reprocess_from(db, dbt_vars=GOLDEN_AS_OF)
    assert "billing_retractions" in candidates[USAGE]
    assert "stale_customer_key" not in candidates[USAGE]
    assert query(db, usage_rows) == before
    assert_equals_full_refresh(db, tmp_path)


@pytest.mark.parametrize("retracted", [False, True])
def test_existing_table_gets_the_new_watermark_in_place(
    db: Path, tmp_path: Path, retracted: bool
) -> None:
    """Upgrade path: a fact built before the column existed needs no --full-refresh."""
    conn = duckdb.connect(str(db))
    conn.execute(f"ALTER TABLE core.{USAGE} DROP COLUMN billing_retraction_watermark")
    conn.close()
    if retracted:
        retract(db, latest_event(db, "customer", CUSTOMER)["event_id"])

    logged = build(db, dbt_vars=GOLDEN_AS_OF)
    # All billing retractions count as unseen; without any, only the usual window is rebuilt.
    assert logged[USAGE] == (date(2024, 1, 5) if retracted else date(2024, 8, 21))
    assert (usage_key(db) == UNKNOWN_KEY) is retracted
    columns = [r[0] for r in query(db, f"DESCRIBE core.{USAGE}")]
    assert "billing_retraction_watermark" in columns
    assert_equals_full_refresh(db, tmp_path)
