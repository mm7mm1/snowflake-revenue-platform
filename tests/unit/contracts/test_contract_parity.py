"""Parity between the CDC contract gate (spec 3.2 rule 3) and the contracts in `contracts/`.

One mutation per rule of the gate table. Each mutated record must be rejected by the local
gate (`srp.local.contract`, what CDC quarantines) and by `srp contracts` (JSON Schema plus
the cross-field rules JSON Schema cannot express), so neither can silently become weaker
than the table. The unmutated records must pass both.
"""

from __future__ import annotations

import copy
import json
from collections.abc import Callable
from typing import Any

import pytest

from srp.contracts.validate import Contracts
from srp.local.contract import validate_billing_event, validate_usage_event

Record = dict[str, Any]
Mutation = Callable[[Record], None]


def _set(path: str, value: Any) -> Mutation:
    """Set (or with value=DELETE remove) a dotted path; integers index lists."""

    def mutate(record: Record) -> None:
        *parents, last = path.split(".")
        target: Any = record
        for part in parents:
            target = target[int(part)] if part.isdigit() else target[part]
        if value is DELETE:
            del target[int(last) if last.isdigit() else last]
        else:
            target[int(last) if last.isdigit() else last] = value

    return mutate


DELETE = object()
OBJ = "data.object."
DISCOUNT = {
    "coupon_id": "WELCOME20",
    "percent_off": 20,
    "duration": "repeating",
    "duration_in_months": 3,
    "start": "2024-03-01T00:00:00Z",
    "end": "2024-06-01T00:00:00Z",
}


def _with_discount(**overrides: Any) -> Mutation:
    return _set(OBJ + "discount", {**DISCOUNT, **overrides})


def _second_item_interval(record: Record) -> None:
    items = record["data"]["object"]["items"]
    items.append(dict(items[0], item_id="si_000001_2", billing_interval="year"))


BILLING_RULES: dict[str, tuple[str, Mutation]] = {
    # envelope
    "event_id non-empty": ("subscription", _set("event_id", "")),
    "entity_id non-empty": ("subscription", _set("entity_id", "")),
    "event_type known": ("subscription", _set("event_type", "subscription.paused")),
    "entity_type matches event_type": ("subscription", _set("entity_type", "invoice")),
    "occurred_at ISO-8601": ("subscription", _set("occurred_at", "2024-03-01 10:00:00")),
    "emitted_at ISO-8601": ("subscription", _set("emitted_at", "2024-03-01T10:00:00+01:00")),
    "entity_version int": ("subscription", _set("entity_version", 1.0)),
    "entity_version >= 1": ("subscription", _set("entity_version", 0)),
    "schema_version in (1, 2)": ("subscription", _set("schema_version", 3)),
    "supersedes_event_id key present": ("subscription", _set("supersedes_event_id", DELETE)),
    "supersedes_event_id null or string": ("subscription", _set("supersedes_event_id", 7)),
    "data.object is an object": ("subscription", _set("data.object", [])),
    # price
    "price_id": ("price", _set(OBJ + "price_id", DELETE)),
    "plan_code in plan table": ("price", _set(OBJ + "plan_code", "gold")),
    "price billing_interval": ("price", _set(OBJ + "billing_interval", "week")),
    "price currency": ("price", _set(OBJ + "currency", "JPY")),
    "unit_amount int": ("price", _set(OBJ + "unit_amount", 4900.0)),
    "unit_amount >= 0": ("price", _set(OBJ + "unit_amount", -1)),
    "active boolean": ("price", _set(OBJ + "active", "true")),
    "plan_tier int (parsed)": ("price", _set(OBJ + "plan_tier", "2")),
    "price created_at (parsed)": ("price", _set(OBJ + "created_at", "2024-01-01")),
    # customer
    "customer_id": ("customer", _set(OBJ + "customer_id", DELETE)),
    "customer currency": ("customer", _set(OBJ + "currency", "CHF")),
    "customer created_at ISO-8601": ("customer", _set(OBJ + "created_at", "yesterday")),
    # subscription
    "subscription_id": ("subscription", _set(OBJ + "subscription_id", DELETE)),
    "subscription customer_id": ("subscription", _set(OBJ + "customer_id", None)),
    "status in list": ("subscription", _set(OBJ + "status", "paused")),
    "subscription currency": ("subscription", _set(OBJ + "currency", "JPY")),
    "items non-empty": ("subscription", _set(OBJ + "items", [])),
    "items array": ("subscription", _set(OBJ + "items", DELETE)),
    "item price_id": ("subscription", _set(OBJ + "items.0.price_id", DELETE)),
    "item billing_interval": ("subscription", _set(OBJ + "items.0.billing_interval", "week")),
    "item billing_interval equal across items": ("subscription", _second_item_interval),
    "item unit_amount >= 0": ("subscription", _set(OBJ + "items.0.unit_amount", -5)),
    "item quantity >= 1": ("subscription", _set(OBJ + "items.0.quantity", 0)),
    "item quantity int": ("subscription", _set(OBJ + "items.0.quantity", 1.5)),
    "discount object or null": ("subscription", _set(OBJ + "discount", "WELCOME20")),
    "percent_off >= 1": ("subscription", _with_discount(percent_off=0)),
    "percent_off <= 100": ("subscription", _with_discount(percent_off=101)),
    "percent_off not negative": ("subscription", _with_discount(percent_off=-50)),
    "percent_off int": ("subscription", _with_discount(percent_off=20.5)),
    "discount duration": ("subscription", _with_discount(duration="once")),
    "discount start ISO-8601": ("subscription", _with_discount(start="2024-03-01")),
    "discount end ISO-8601": ("subscription", _with_discount(end="soon")),
    "discount end > start": ("subscription", _with_discount(end="2024-02-01T00:00:00Z")),
    "cancellation_reason in list": ("subscription", _set(OBJ + "cancellation_reason", "fraud")),
    "current_period_start < current_period_end": (
        "subscription",
        _set(OBJ + "current_period_end", "2024-03-01T00:00:00Z"),
    ),
    "current_period_start ISO-8601": ("subscription", _set(OBJ + "current_period_start", 1)),
    "trial_start null or ISO (parsed)": ("subscription", _set(OBJ + "trial_start", "n/a")),
    "ended_at null or ISO (parsed)": ("subscription", _set(OBJ + "ended_at", "2024-13-01")),
    "start_date ISO (parsed)": ("subscription", _set(OBJ + "start_date", None)),
    "cancel_at_period_end boolean (parsed)": (
        "subscription",
        _set(OBJ + "cancel_at_period_end", "no"),
    ),
    # invoice
    "invoice_id": ("invoice", _set(OBJ + "invoice_id", DELETE)),
    "invoice customer_id": ("invoice", _set(OBJ + "customer_id", "")),
    "invoice currency": ("invoice", _set(OBJ + "currency", "JPY")),
    "invoice status in list": ("invoice", _set(OBJ + "status", "draft")),
    "lines array": ("invoice", _set(OBJ + "lines", {"line": 1})),
    "line amount int": ("invoice", _set(OBJ + "lines.0.amount", "24500")),
    "line discount_amount >= 0": ("invoice", _set(OBJ + "lines.0.discount_amount", -1)),
    "line period_start <= period_end": (
        "invoice",
        _set(OBJ + "lines.0.period_end", "2024-02-01T00:00:00Z"),
    ),
    "line period_end ISO-8601": ("invoice", _set(OBJ + "lines.0.period_end", "2024-04-01")),
    "line_type in list (parsed)": ("invoice", _set(OBJ + "lines.0.line_type", "tax")),
    "line quantity >= 1 (parsed)": ("invoice", _set(OBJ + "lines.0.quantity", 0)),
    "total int": ("invoice", _set(OBJ + "total", 245.0)),
    "amount_paid int": ("invoice", _set(OBJ + "amount_paid", None)),
    "amount_paid >= 0": ("invoice", _set(OBJ + "amount_paid", -100)),
    "subtotal int (parsed)": ("invoice", _set(OBJ + "subtotal", "x")),
    "invoice_date ISO (parsed)": ("invoice", _set(OBJ + "invoice_date", "2024-03-01")),
    "next_payment_attempt null or ISO (parsed)": (
        "invoice",
        _set(OBJ + "next_payment_attempt", "tomorrow"),
    ),
    # payment
    "payment_id": ("payment", _set(OBJ + "payment_id", DELETE)),
    "payment invoice_id": ("payment", _set(OBJ + "invoice_id", DELETE)),
    "payment amount > 0": ("payment", _set(OBJ + "amount", 0)),
    "payment amount int": ("payment", _set(OBJ + "amount", 245.5)),
    "payment currency": ("payment", _set(OBJ + "currency", "JPY")),
    "payment status in list": ("payment", _set(OBJ + "status", "pending")),
    "attempt_number <= 4": ("payment", _set(OBJ + "attempt_number", 5)),
    "attempt_number >= 1": ("payment", _set(OBJ + "attempt_number", 0)),
    "attempted_at ISO (parsed)": ("payment", _set(OBJ + "attempted_at", "now")),
    # refund
    "refund_id": ("refund", _set(OBJ + "refund_id", DELETE)),
    "refund payment_id": ("refund", _set(OBJ + "payment_id", DELETE)),
    "refund amount > 0": ("refund", _set(OBJ + "amount", 0)),
    "refund currency": ("refund", _set(OBJ + "currency", "JPY")),
    "refunded_at ISO (parsed)": ("refund", _set(OBJ + "refunded_at", "2024-03-10")),
}

USAGE_RULES: dict[str, Mutation] = {
    "event_id non-empty": _set("event_id", ""),
    "customer_id non-empty": _set("customer_id", DELETE),
    "event_name in list": _set("event_name", "purchase"),
    "occurred_at ISO-8601": _set("occurred_at", "2024-03-01T10:00Z"),
    "user_id (NOT NULL in CLEAN)": _set("user_id", None),
    "received_at ISO (NOT NULL in CLEAN)": _set("received_at", "later"),
    "duration_ms int >= 0 (parsed)": _set("properties.duration_ms", -1),
}


@pytest.fixture(scope="module")
def contracts() -> Contracts:
    return Contracts()


@pytest.fixture
def billing_records(make) -> dict[str, Record]:
    objects = {
        "price": ("price.created", "price_growth_month_eur_v1", make.price_obj()),
        "customer": ("customer.created", "cus_000001", make.customer_obj()),
        "subscription": ("subscription.created", "sub_000001", make.subscription_obj()),
        "invoice": ("invoice.finalized", "in_000001", make.invoice_obj()),
        "payment": ("payment.succeeded", "py_000001", make.payment_obj()),
        "refund": ("refund.created", "re_000001", make.refund_obj()),
    }
    return {
        entity: json.loads(make.billing_event(f"evt_{i}", event_type, entity_id, obj))
        for i, (entity, (event_type, entity_id, obj)) in enumerate(objects.items())
    }


def test_unmutated_records_pass_both(billing_records, contracts, make) -> None:
    for entity, record in billing_records.items():
        assert validate_billing_event(record) == [], entity
        assert contracts.json_problem("billing", record) is None, entity
    with_discount = copy.deepcopy(billing_records["subscription"])
    _with_discount()(with_discount)
    assert validate_billing_event(with_discount) == []
    assert contracts.json_problem("billing", with_discount) is None
    usage = json.loads(make.usage_event("use_1"))
    usage["properties"]["duration_ms"] = 5321
    assert validate_usage_event(usage) == []
    assert contracts.json_problem("usage", usage) is None


@pytest.mark.parametrize("rule", sorted(BILLING_RULES))
def test_billing_rule_is_enforced_by_gate_and_contracts(
    rule: str, billing_records, contracts
) -> None:
    entity, mutate = BILLING_RULES[rule]
    record = copy.deepcopy(billing_records[entity])
    mutate(record)
    assert validate_billing_event(record), f"local CDC gate accepts: {rule}"
    assert contracts.json_problem("billing", record), f"contracts/ accept: {rule}"


@pytest.mark.parametrize("rule", sorted(USAGE_RULES))
def test_usage_rule_is_enforced_by_gate_and_contracts(rule: str, contracts, make) -> None:
    record = json.loads(make.usage_event("use_1"))
    record["properties"]["duration_ms"] = 10
    USAGE_RULES[rule](record)
    assert validate_usage_event(record), f"local CDC gate accepts: {rule}"
    assert contracts.json_problem("usage", record), f"contracts/ accept: {rule}"
