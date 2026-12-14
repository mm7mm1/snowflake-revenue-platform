"""TRY_PARSE_JSON equivalent and the rule-3 contract checks."""

from __future__ import annotations

import json

import pytest

from srp.local.contract import (
    INVALID_JSON,
    is_iso_timestamp,
    try_parse_json,
    validate_billing_event,
    validate_usage_event,
)


@pytest.mark.parametrize(
    "line",
    [
        '{"event_id": "evt_1"',  # truncated
        "",
        '{"a": 1, "a": 2}',  # duplicate keys (Snowflake PARSE_JSON rejects them)
        '{"a": NaN}',
        '{"a": "\\ud800"}',  # lone surrogate (DuckDB JSON rejects it)
        "not json",
    ],
)
def test_try_parse_json_returns_invalid(line: str) -> None:
    assert try_parse_json(line) is INVALID_JSON


def test_try_parse_json_accepts_non_objects_for_contract_check() -> None:
    assert try_parse_json("null") is None
    assert validate_billing_event(try_parse_json("[1, 2]")) == ["envelope is not a JSON object"]


def test_valid_events_have_no_violations(make) -> None:
    events = [
        make.billing_event("e1", "price.created", "p", make.price_obj()),
        make.billing_event("e2", "customer.created", "c", make.customer_obj()),
        make.billing_event("e3", "subscription.created", "s", make.subscription_obj()),
        make.billing_event("e4", "invoice.finalized", "i", make.invoice_obj()),
        make.billing_event("e5", "payment.succeeded", "py", make.payment_obj()),
        make.billing_event("e6", "refund.created", "r", make.refund_obj()),
    ]
    for line in events:
        assert validate_billing_event(json.loads(line)) == [], line


def test_schema_v2_additions_are_ignored(make) -> None:
    event = json.loads(make.billing_event("e1", "invoice.paid", "i", make.invoice_obj()))
    event["schema_version"] = 2
    event["source_region"] = "eu-west"
    event["data"]["object"]["tax_behavior"] = "exclusive"
    assert validate_billing_event(event) == []


def _violations(make, mutate, event_type="subscription.updated", obj=None) -> list[str]:
    event = json.loads(make.billing_event("e1", event_type, "x", obj or make.subscription_obj()))
    mutate(event)
    return validate_billing_event(event)


def test_missing_envelope_field(make) -> None:
    assert _violations(make, lambda e: e.pop("emitted_at")) == ["missing field: emitted_at"]
    assert _violations(make, lambda e: e.pop("supersedes_event_id")) == [
        "missing field: supersedes_event_id"
    ]


def test_unknown_event_type(make) -> None:
    def mutate(e):
        e["event_type"] = "subscription.paused"

    assert _violations(make, mutate) == ["unknown event_type: subscription.paused"]


def test_bad_timestamps(make) -> None:
    def mutate(e):
        e["occurred_at"] = "2024-02-30T10:00:00Z"
        e["emitted_at"] = "2024-03-01 10:00:00"

    assert _violations(make, mutate) == [
        "invalid timestamp: occurred_at",
        "invalid timestamp: emitted_at",
    ]


def test_unknown_currency(make) -> None:
    def mutate(e):
        e["data"]["object"]["currency"] = "JPY"

    assert _violations(make, mutate) == ["unknown currency: JPY"]


def test_non_positive_quantity(make) -> None:
    obj = make.subscription_obj(quantity=0)
    assert _violations(make, lambda e: None, obj=obj) == [
        "non-positive quantity: data.object.items[0].quantity"
    ]


def test_amounts_must_be_integers(make) -> None:
    def mutate(e):
        e["data"]["object"]["total"] = 245.0
        e["data"]["object"]["lines"][0]["amount"] = "24500"

    violations = _violations(make, mutate, "invoice.finalized", make.invoice_obj())
    assert violations == [
        "non-integer amount: data.object.total",
        "non-integer amount: data.object.lines[0].amount",
    ]


def test_refund_amount_must_be_positive(make) -> None:
    assert _violations(make, lambda e: None, "refund.created", make.refund_obj(0)) == [
        "non-positive refund amount: data.object.amount"
    ]


def test_usage_event_contract(make) -> None:
    assert validate_usage_event(json.loads(make.usage_event("u1"))) == []
    bad = json.loads(make.usage_event("u1", event_name="purchase"))
    del bad["user_id"]
    assert validate_usage_event(bad) == ["missing field: user_id", "unknown event_name: purchase"]


def test_iso_timestamp_format() -> None:
    assert is_iso_timestamp("2024-03-15T10:22:31Z")
    assert not is_iso_timestamp("2024-03-15T10:22:31+00:00")
    assert not is_iso_timestamp("2024-03-15T10:22:31.123Z")
