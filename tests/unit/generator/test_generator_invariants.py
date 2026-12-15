"""Business rules of spec section 6 and entity invariants of 2.1.3-2.1.6 on the clean stream."""

from __future__ import annotations

from collections import defaultdict
from datetime import UTC, datetime, timedelta
from itertools import pairwise
from typing import Any

import pytest

from srp.contracts import Contracts
from srp.generator.simulator import SimulationResult
from srp.generator.timeutil import add_months

Envelope = dict[str, Any]


def ts(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)


def by_type(envelopes: list[Envelope], *event_types: str) -> list[Envelope]:
    return [e for e in envelopes if e["event_type"] in event_types]


def latest_objects(envelopes: list[Envelope], entity_type: str) -> dict[str, dict[str, Any]]:
    latest: dict[str, tuple[tuple[str, int], dict[str, Any]]] = {}
    for event in envelopes:
        if event["entity_type"] != entity_type:
            continue
        key = (event["occurred_at"], event["entity_version"])
        if event["entity_id"] not in latest or key > latest[event["entity_id"]][0]:
            latest[event["entity_id"]] = (key, event["data"]["object"])
    return {entity_id: value[1] for entity_id, value in latest.items()}


def test_clean_events_satisfy_the_contracts(
    small_envelopes: list[Envelope], contracts: Contracts
) -> None:
    problems = [contracts.json_problem("billing", e) for e in small_envelopes]
    assert [p for p in problems if p] == []


def test_entity_versions_increase_with_occurred_at(small_envelopes: list[Envelope]) -> None:
    history: dict[str, list[tuple[datetime, int]]] = defaultdict(list)
    for event in small_envelopes:
        history[event["entity_id"]].append((ts(event["occurred_at"]), event["entity_version"]))
        assert ts(event["emitted_at"]) >= ts(event["occurred_at"])
    for entity_id, entries in history.items():
        entries.sort()
        assert [version for _, version in entries] == list(range(1, len(entries) + 1)), entity_id
        stamps = [stamp for stamp, _ in entries]
        assert len(set(stamps)) == len(stamps), entity_id


def test_event_ids_are_unique_and_money_is_integer(small_envelopes: list[Envelope]) -> None:
    ids = [e["event_id"] for e in small_envelopes]
    assert len(ids) == len(set(ids))
    for event in by_type(small_envelopes, "payment.succeeded", "payment.failed", "refund.created"):
        assert type(event["data"]["object"]["amount"]) is int


def test_invoice_arithmetic_invariants(small_envelopes: list[Envelope]) -> None:
    invoices = [e["data"]["object"] for e in small_envelopes if e["entity_type"] == "invoice"]
    assert invoices
    for invoice in invoices:
        lines = invoice["lines"]
        assert invoice["subtotal"] == sum(line["amount"] for line in lines)
        assert invoice["discount_total"] == sum(line["discount_amount"] for line in lines)
        assert invoice["total"] == invoice["subtotal"] - invoice["discount_total"]
        assert invoice["amount_remaining"] == invoice["total"] - invoice["amount_paid"]
        assert all(line["discount_amount"] >= 0 for line in lines)
        if invoice["billing_reason"] == "subscription_update":
            assert {line["line_type"] for line in lines} == {"proration"}
            assert invoice["total"] > 0
        else:
            assert {line["line_type"] for line in lines} == {"subscription"}
        if invoice["status"] == "paid":
            assert invoice["amount_paid"] == invoice["total"]


def test_refunds_never_exceed_the_payment(small_sim: SimulationResult) -> None:
    refunded: dict[str, int] = defaultdict(int)
    reasons = set()
    for refund in small_sim.refunds:
        payment = small_sim.payments[refund.payment_id]
        assert payment.status == "succeeded"
        assert refund.amount > 0
        assert refund.refunded_at > payment.attempted_at
        refunded[refund.payment_id] += refund.amount
        assert refunded[refund.payment_id] <= payment.amount
        reasons.add(refund.reason)
    assert reasons == {"service_issue", "subscription_canceled"}


def test_service_issue_refunds_are_10_to_50_percent(small_sim: SimulationResult) -> None:
    for refund in small_sim.refunds:
        if refund.reason == "service_issue":
            share = refund.amount / small_sim.payments[refund.payment_id].amount
            assert 0.095 <= share <= 0.505


def test_dunning_schedule_and_outcomes(small_sim: SimulationResult) -> None:
    attempts: dict[str, list[Any]] = defaultdict(list)
    for payment in small_sim.payments.values():
        attempts[payment.invoice_id].append(payment)
    outcomes = set()
    for invoice_id, tries in attempts.items():
        tries.sort(key=lambda p: p.attempt_number)
        assert [p.attempt_number for p in tries] == list(range(1, len(tries) + 1))
        first = tries[0].attempted_at
        for payment, offset in zip(tries[1:], (3, 5, 7), strict=False):
            assert payment.attempted_at == first + timedelta(days=offset)
        assert all(p.status == "failed" for p in tries[:-1])
        invoice = small_sim.invoices[invoice_id]
        subscription = small_sim.subscriptions[invoice.subscription_id]
        if tries[-1].status == "succeeded":
            assert invoice.status == "paid"
            outcomes.add("recovered" if len(tries) > 1 else "paid")
        elif len(tries) == 4:
            assert invoice.status == "uncollectible"
            assert subscription.status == "canceled"
            assert subscription.cancellation_reason == "payment_failed"
            outcomes.add("involuntary_churn")
        elif invoice.status == "void":
            assert subscription.cancellation_reason == "customer_request"
            outcomes.add("voided")
    assert {"paid", "recovered", "involuntary_churn", "voided"} <= outcomes


def test_past_due_only_during_dunning(small_envelopes: list[Envelope]) -> None:
    for event in by_type(small_envelopes, "subscription.updated"):
        previous = event["data"].get("previous_attributes", {})
        if event["data"]["object"]["status"] == "past_due":
            assert previous.get("status") == "active"


def test_trials_last_14_days_have_no_invoices_and_end_by_rule(small_sim: SimulationResult) -> None:
    trial_subs = [s for s in small_sim.subscriptions.values() if s.trial_start is not None]
    assert trial_subs
    outcomes = set()
    for sub in trial_subs:
        assert sub.trial_end == sub.trial_start + timedelta(days=14)
        invoices = [
            i for i in small_sim.invoices.values() if i.subscription_id == sub.subscription_id
        ]
        assert all(i.invoice_date > sub.trial_end for i in invoices)
        if sub.cancellation_reason == "trial_expired":
            assert sub.ended_at == sub.trial_end
            assert invoices == []
            outcomes.add("expired")
        elif invoices:
            outcomes.add("converted")
    assert outcomes == {"expired", "converted"}


def test_discount_rules(small_sim: SimulationResult) -> None:
    coupons = set()
    for sub in small_sim.subscriptions.values():
        discount = sub.discount
        if discount is None:
            continue
        coupons.add(discount.coupon_id)
        paid_start = sub.trial_end or sub.start_date
        assert discount.start == paid_start
        if discount.coupon_id == "WELCOME20":
            assert discount.percent_off == 20
            assert discount.end == add_months(discount.start, 3)
            assert sub.items[0].billing_interval == "month"
        else:
            assert (discount.coupon_id, discount.percent_off, discount.end) == (
                "PARTNER10",
                10,
                None,
            )
    assert coupons == {"WELCOME20", "PARTNER10"}


def test_downgrades_apply_at_period_end_and_upgrades_prorate(
    small_envelopes: list[Envelope],
) -> None:
    tier = {"starter": 1, "growth": 2, "scale": 3, "enterprise": 4, "premium_support": 0}

    def size(items: list[dict[str, Any]]) -> tuple[int, int, int]:
        base = items[0]
        return tier[base["plan_code"]], base["quantity"], len(items)

    invoices_at = {
        (e["data"]["object"]["subscription_id"], e["occurred_at"])
        for e in by_type(small_envelopes, "invoice.finalized")
        if e["data"]["object"]["billing_reason"] == "subscription_update"
    }
    seen = {"upgrade": 0, "downgrade": 0}
    for event in by_type(small_envelopes, "subscription.updated"):
        previous = event["data"].get("previous_attributes", {})
        if "items" not in previous:
            continue
        obj = event["data"]["object"]
        before, after = size(previous["items"]), size(obj["items"])
        if after[0] < before[0] or after[1] < before[1] or after[2] < before[2]:
            seen["downgrade"] += 1
            assert obj["current_period_start"] == event["occurred_at"]
        else:
            seen["upgrade"] += 1
            invoice_time = (ts(event["occurred_at"]) + timedelta(seconds=1)).strftime(
                "%Y-%m-%dT%H:%M:%SZ"
            )
            assert (obj["subscription_id"], invoice_time) in invoices_at
    assert seen["upgrade"] > 0 and seen["downgrade"] > 0


def test_cancellations(small_sim: SimulationResult) -> None:
    kinds = set()
    for sub in small_sim.subscriptions.values():
        if sub.status != "canceled":
            continue
        assert sub.ended_at is not None and sub.canceled_at is not None
        if sub.cancel_at_period_end:
            assert sub.ended_at == sub.current_period_end
            assert sub.canceled_at < sub.ended_at
            kinds.add("period_end")
        elif sub.cancellation_reason == "customer_request":
            kinds.add("immediate")
    assert kinds == {"period_end", "immediate"}
    prorated = [r for r in small_sim.refunds if r.reason == "subscription_canceled"]
    assert prorated
    for refund in prorated:
        invoice = small_sim.invoices[refund.invoice_id]
        sub = small_sim.subscriptions[invoice.subscription_id]
        assert sub.items[0].billing_interval == "year"
        assert sub.ended_at is not None and refund.refunded_at - sub.ended_at == timedelta(
            seconds=60
        )


def test_reactivation_creates_a_new_subscription_for_the_same_customer(
    small_sim: SimulationResult,
) -> None:
    reactivated = [c for c, tags in small_sim.scenarios.items() if "reactivated" in tags]
    assert reactivated
    for customer_id in reactivated:
        subs = [small_sim.subscriptions[s] for s in small_sim.customer_subscriptions[customer_id]]
        assert len(subs) >= 2
        for earlier, later in pairwise(subs):
            assert earlier.ended_at is not None
            gap = later.start_date - earlier.ended_at
            assert timedelta(days=30) <= gap <= timedelta(days=181)
            assert later.trial_start is None


def test_prices_are_immutable_and_growth_reprices_for_new_sales(
    small_envelopes: list[Envelope],
) -> None:
    amounts: dict[str, set[int]] = defaultdict(set)
    for event in small_envelopes:
        obj = event["data"]["object"]
        if event["entity_type"] == "price":
            amounts[obj["price_id"]].add(obj["unit_amount"])
        elif event["entity_type"] == "subscription":
            for entry in obj["items"]:
                amounts[entry["price_id"]].add(entry["unit_amount"])
    assert all(len(values) == 1 for values in amounts.values())
    change = datetime(2025, 7, 1, tzinfo=UTC)
    for event in by_type(small_envelopes, "subscription.created"):
        base = event["data"]["object"]["items"][0]
        if base["plan_code"] == "growth":
            expected = "_v2" if ts(event["occurred_at"]) >= change else "_v1"
            assert base["price_id"].endswith(expected)
    prices = latest_objects(small_envelopes, "price")
    assert not prices["price_growth_month_usd_v1"]["active"]
    assert prices["price_growth_month_usd_v2"]["active"]


def test_mix_of_intervals_currencies_and_synthetic_identities(small_sim: SimulationResult) -> None:
    first_subs = [small_sim.subscriptions[s[0]] for s in small_sim.customer_subscriptions.values()]
    annual = sum(1 for s in first_subs if s.interval == "year")
    assert 0.2 < annual / len(first_subs) < 0.5
    assert all(s.interval == "year" for s in first_subs if s.items[0].plan_code == "enterprise")
    assert {c.currency for c in small_sim.customers.values()} == {"USD", "EUR", "GBP"}
    assert all(c.email.endswith("@example.com") for c in small_sim.customers.values())
    for version in small_sim.crm_versions:
        assert version.row["owner_email"].endswith("@example.com")


@pytest.mark.parametrize("share", ["trial", "discount_welcome20", "crm_segment_change"])
def test_scenario_shares_are_plausible(small_sim: SimulationResult, share: str) -> None:
    tagged = sum(1 for tags in small_sim.scenarios.values() if share in tags)
    assert 0 < tagged < len(small_sim.customers)
