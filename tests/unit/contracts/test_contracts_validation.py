"""Source data contracts: schemas load, accept compatible records and reject violations."""

from __future__ import annotations

import copy
import json
from pathlib import Path
from typing import Any

import pytest

from srp.contracts import INVALID_JSON, Contracts, check_json_line, validate_landing
from srp.contracts.validate import validate_csv_text


@pytest.fixture(scope="module")
def contracts() -> Contracts:
    return Contracts()


SUBSCRIPTION = {
    "subscription_id": "sub_000042",
    "customer_id": "cus_000017",
    "status": "active",
    "currency": "EUR",
    "items": [
        {
            "item_id": "si_000042_1",
            "price_id": "price_growth_month_eur_v1",
            "plan_code": "growth",
            "billing_interval": "month",
            "unit_amount": 4900,
            "quantity": 5,
        }
    ],
    "discount": {
        "coupon_id": "WELCOME20",
        "percent_off": 20,
        "duration": "repeating",
        "duration_in_months": 3,
        "start": "2024-03-01T00:00:00Z",
        "end": "2024-06-01T00:00:00Z",
    },
    "trial_start": None,
    "trial_end": None,
    "current_period_start": "2024-03-01T00:00:00Z",
    "current_period_end": "2024-04-01T00:00:00Z",
    "cancel_at_period_end": False,
    "canceled_at": None,
    "ended_at": None,
    "cancellation_reason": None,
    "start_date": "2024-03-01T00:00:00Z",
    "created_at": "2024-03-01T00:00:00Z",
}
REFUND = {
    "refund_id": "re_000001",
    "payment_id": "py_00000001",
    "invoice_id": "in_00000001",
    "customer_id": "cus_000017",
    "amount": 1000,
    "currency": "EUR",
    "reason": "service_issue",
    "refunded_at": "2024-03-10T12:00:00Z",
}


def envelope(event_type: str, obj: dict[str, Any], **overrides: Any) -> dict[str, Any]:
    event = {
        "event_id": "evt_3f9c2a1b7d004e21",
        "event_type": event_type,
        "schema_version": 1,
        "occurred_at": "2024-03-15T10:22:31Z",
        "emitted_at": "2024-03-15T10:22:35Z",
        "entity_type": event_type.split(".", maxsplit=1)[0],
        "entity_id": "sub_000042",
        "entity_version": 3,
        "supersedes_event_id": None,
        "data": {"object": copy.deepcopy(obj), "previous_attributes": {"status": "trialing"}},
    }
    event.update(overrides)
    return event


def test_schema_files_are_valid_draft_2020_12(contracts: Contracts) -> None:
    schemas = sorted(contracts.root.rglob("*.schema.json"))
    assert len(schemas) == 9
    for path in schemas:
        assert json.loads(path.read_text())["$schema"].endswith("/draft/2020-12/schema")


def test_spec_example_subscription_event_is_valid(contracts: Contracts) -> None:
    assert contracts.json_problem("billing", envelope("subscription.updated", SUBSCRIPTION)) is None


def test_v2_fields_and_unknown_fields_are_accepted(contracts: Contracts) -> None:
    obj = dict(SUBSCRIPTION, collection_method="charge_automatically", future_field={"x": 1})
    event = envelope("subscription.updated", obj, schema_version=2, source_region="eu-west")
    event["brand_new_envelope_field"] = True
    assert contracts.json_problem("billing", event) is None


def mutate_quantity(event: dict[str, Any]) -> None:
    event["data"]["object"]["items"][0]["quantity"] = -5


def mutate_currency(event: dict[str, Any]) -> None:
    event["data"]["object"]["currency"] = "JPY"


@pytest.mark.parametrize(
    ("mutate", "reason"),
    [
        (mutate_quantity, "data.object.items[*].quantity minimum"),
        (mutate_currency, "data.object.currency enum"),
        (lambda e: e.pop("occurred_at"), "<root> required occurred_at"),
        (lambda e: e.update(event_type="subscription.paused"), "event_type enum"),
        (lambda e: e.update(occurred_at="2024/03/15 10:22:31"), "occurred_at pattern"),
        (lambda e: e.update(entity_type="invoice"), "entity_type const"),
        (lambda e: e.update(schema_version=3), "schema_version enum"),
        (lambda e: e["data"].pop("object"), "data required object"),
    ],
)
def test_subscription_contract_violations(contracts: Contracts, mutate: Any, reason: str) -> None:
    event = envelope("subscription.updated", SUBSCRIPTION)
    mutate(event)
    assert contracts.json_problem("billing", event) == f"CONTRACT_VIOLATION: {reason}"


@pytest.mark.parametrize(
    ("amount", "reason"),
    [(0, "data.object.amount minimum"), (12.5, "data.object.amount type")],
)
def test_refund_amount_must_be_a_positive_integer(
    contracts: Contracts, amount: Any, reason: str
) -> None:
    event = envelope(
        "refund.created", dict(REFUND, amount=amount), entity_id="re_000001", entity_version=1
    )
    assert contracts.json_problem("billing", event) == f"CONTRACT_VIOLATION: {reason}"


def test_non_synthetic_email_is_rejected(contracts: Contracts) -> None:
    customer = {
        "customer_id": "cus_000017",
        "crm_account_id": None,
        "email": "someone@realcompany.test",
        "name": "Fictional Customer",
        "currency": "USD",
        "country_code": "US",
        "created_at": "2024-03-01T00:00:00Z",
    }
    event = envelope("customer.created", customer, entity_id="cus_000017", entity_version=1)
    assert (
        contracts.json_problem("billing", event) == "CONTRACT_VIOLATION: data.object.email pattern"
    )
    customer["email"] = "billing+cus_000017@example.com"
    assert contracts.json_problem("billing", envelope("customer.created", customer)) is None


def test_forever_discount_must_not_end(contracts: Contracts) -> None:
    obj = copy.deepcopy(SUBSCRIPTION)
    obj["discount"].update(coupon_id="PARTNER10", percent_off=10, duration="forever")
    problem = contracts.json_problem("billing", envelope("subscription.updated", obj))
    assert problem is not None and "discount" in problem


def test_invalid_json_line(contracts: Contracts) -> None:
    reason, record = check_json_line(contracts, "billing", b'{"event_id":"evt_1","event_ty')
    assert (reason, record) == (INVALID_JSON, None)


def test_usage_event_contract(contracts: Contracts) -> None:
    usage = {
        "event_id": "use_9a8b7c6d5e4f3a21",
        "event_name": "report_created",
        "occurred_at": "2024-03-15T10:22:31Z",
        "received_at": "2024-03-15T10:22:33Z",
        "customer_id": "cus_000017",
        "user_id": "usr_000017_03",
        "properties": {
            "feature": "reports",
            "duration_ms": 5321,
            "client": {"platform": "web", "app_version": "4.12.0"},
        },
    }
    assert contracts.json_problem("usage", usage) is None
    del usage["customer_id"]
    assert (
        contracts.json_problem("usage", usage) == "CONTRACT_VIOLATION: <root> required customer_id"
    )


CRM_V1 = (
    "account_id,account_name,billing_customer_id,segment,industry,country_code,region,"
    "owner_email,employee_band,is_deleted,modified_at"
)
CRM_ROW = (
    'ACC-000017,"Quiet Labs, 0017",cus_000017,SMB,Software,DE,EMEA,'
    "a@example.com,11-50,false,2024-03-01T10:00:00Z"
)


def test_crm_v1_and_v2_headers(contracts: Contracts) -> None:
    v1 = validate_csv_text(contracts, "crm", f"{CRM_V1}\n{CRM_ROW}\n")
    assert (v1.valid, v1.invalid, v1.drift) == (1, {}, {})
    v2 = validate_csv_text(contracts, "crm", f"{CRM_V1},customer_tier\n{CRM_ROW},strategic\n")
    assert v2.valid == 1
    assert v2.drift == {"column customer_tier (v2)": 1}


def test_crm_unknown_column_is_drift_not_an_error(contracts: Contracts) -> None:
    report = validate_csv_text(contracts, "crm", f"{CRM_V1},nps_score\n{CRM_ROW},9\n")
    assert report.valid == 1
    assert report.drift == {"unknown column nps_score": 1}


@pytest.mark.parametrize(
    ("row", "reason"),
    [
        (CRM_ROW.replace(",SMB,", ",STARTUP,"), "segment allowed_values"),
        (CRM_ROW.replace(",false,", ",yes,"), "is_deleted allowed_values"),
        (CRM_ROW.replace("2024-03-01T10:00:00Z", "2024-03-01"), "modified_at type"),
        (CRM_ROW.replace("ACC-000017", ""), "account_id not_null"),
        (CRM_ROW + ",extra", "column_count"),
    ],
)
def test_crm_row_violations(contracts: Contracts, row: str, reason: str) -> None:
    report = validate_csv_text(contracts, "crm", f"{CRM_V1}\n{row}\n")
    assert report.invalid == {f"CONTRACT_VIOLATION: {reason}": 1}


def test_crm_header_must_start_with_v1_columns(contracts: Contracts) -> None:
    header = CRM_V1.replace("segment,", "")
    report = validate_csv_text(contracts, "crm", f"{header}\n{CRM_ROW}\n")
    assert report.invalid == {"CONTRACT_VIOLATION: header_mismatch": 1}


@pytest.mark.parametrize(
    ("row", "reason"),
    [
        ("2024-03-01,EUR,1.085000,2024-03-01T16:00:00Z", None),
        ("2024-03-01,EUR,0,2024-03-01T16:00:00Z", "rate_to_usd minimum_exclusive"),
        ("2024-02-30,EUR,1.085000,2024-03-01T16:00:00Z", "rate_date type"),
        ("2024-03-01,CHF,0.950000,2024-03-01T16:00:00Z", "currency allowed_values"),
    ],
)
def test_fx_rows(contracts: Contracts, row: str, reason: str | None) -> None:
    report = validate_csv_text(
        contracts, "fx", f"rate_date,currency,rate_to_usd,published_at\n{row}\n"
    )
    assert report.invalid == ({} if reason is None else {f"CONTRACT_VIOLATION: {reason}": 1})


def test_validate_landing_counts_per_source(tmp_path: Path, contracts: Contracts) -> None:
    billing = (
        tmp_path
        / "billing"
        / "events"
        / "date=2024-03-16"
        / "billing_events_20240316T000000Z_000.jsonl"
    )
    billing.parent.mkdir(parents=True)
    good = json.dumps(envelope("subscription.updated", SUBSCRIPTION))
    billing.write_text(f"{good}\n{good[:40]}\n", encoding="utf-8")
    report = validate_landing(tmp_path, contracts)
    assert report.sources["billing"].records == 2
    assert report.sources["billing"].valid == 1
    assert report.sources["billing"].invalid == {INVALID_JSON: 1}
    assert "billing" in report.render()


REPO_ROOT = Path(__file__).resolve().parents[3]


@pytest.mark.parametrize("landing", ["data/samples/landing", "tests/golden/landing"])
def test_full_contracts_and_cdc_rule3_reject_the_same_records(
    contracts: Contracts, landing: str
) -> None:
    local = pytest.importorskip("srp.local.contract")
    root = REPO_ROOT / landing
    if not root.is_dir():
        pytest.skip(f"{landing} does not exist")
    checked = 0
    for prefix, source, rule3 in (
        ("billing", "billing", local.validate_billing_event),
        ("product", "usage", local.validate_usage_event),
    ):
        for path in sorted((root / prefix).rglob("*.jsonl")):
            for line in path.read_text(encoding="utf-8").splitlines():
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                full = contracts.json_problem(source, record)
                assert (full is not None) == bool(rule3(record)), (path.name, full)
                checked += 1
    assert checked > 0
