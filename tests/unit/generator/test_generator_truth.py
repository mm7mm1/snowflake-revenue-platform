"""Ground truth (computed from simulation state) agrees with an independent replay of events."""

from __future__ import annotations

import csv
from collections import defaultdict
from datetime import date, timedelta
from decimal import Decimal
from types import ModuleType
from typing import TYPE_CHECKING, Any

import pytest

from srp.contracts import Contracts
from srp.generator.simulator import SimulationResult
from srp.generator.truth import customer_month_end_mrr, customer_month_rows

if TYPE_CHECKING:  # annotations only; fixtures come from conftest.py
    from conftest import Run


def replay_rows(
    oracle: ModuleType, events: list[dict[str, Any]], end: date
) -> list[tuple[str, str, str]]:
    replay = oracle.Replay.from_events(events)
    series = replay.customer_month_end_mrr(end)
    return [
        (customer_id, month.isoformat(), oracle.fmt(value))
        for customer_id, rows in series.items()
        for month, value in rows
    ]


def truth_rows(run: Run) -> list[tuple[str, str, str]]:
    return [
        (r["customer_id"], r["month"], r["mrr_usd"])
        for r in run.truth_rows("customer_month_end_mrr.csv")
    ]


def effective_events(oracle: ModuleType, run: Run, contracts: Contracts) -> list[dict[str, Any]]:
    return oracle.load_billing_events(
        run.landing, lambda record: contracts.json_problem("billing", record) is None
    )


def test_clean_event_stream_replays_to_the_truth(
    oracle: ModuleType, small_sim: SimulationResult, small_envelopes: list[dict[str, Any]]
) -> None:
    expected = customer_month_rows(customer_month_end_mrr(small_sim))
    assert replay_rows(oracle, small_envelopes, small_sim.config.end) == expected
    assert any(Decimal(row[2]) > 0 for row in expected)


@pytest.mark.parametrize("run_name", ["tiny_run", "tiny_clean_run", "small_run"])
def test_landing_replays_to_the_truth_despite_anomalies(
    oracle: ModuleType, contracts: Contracts, run_name: str, request: pytest.FixtureRequest
) -> None:
    run: Run = request.getfixturevalue(run_name)
    events = effective_events(oracle, run, contracts)
    assert replay_rows(oracle, events, run.config.end) == truth_rows(run)


def test_customer_months_run_from_first_activity_to_window_end(tiny_run: Run) -> None:
    months: dict[str, list[str]] = defaultdict(list)
    for customer_id, month, _ in truth_rows(tiny_run):
        months[customer_id].append(month)
    assert len(months) == tiny_run.config.profile.customers
    last = tiny_run.config.end.replace(day=1).isoformat()
    for customer_id, series in months.items():
        assert series == sorted(series), customer_id
        assert series[-1] == last
        assert len(series) == len(set(series))


def spot_rates(run: Run) -> dict[tuple[str, date], Decimal]:
    published: dict[tuple[str, date], tuple[str, Decimal]] = {}
    for path in sorted((run.landing / "fx").rglob("*.csv")):
        with path.open(encoding="utf-8", newline="") as handle:
            for row in csv.DictReader(handle):
                key = (row["currency"], date.fromisoformat(row["rate_date"]))
                if key not in published or row["published_at"] > published[key][0]:
                    published[key] = (row["published_at"], Decimal(row["rate_to_usd"]))
    return {key: value[1] for key, value in published.items()}


def test_monthly_cash_and_attempts_match_the_landing(
    oracle: ModuleType, contracts: Contracts, tiny_run: Run
) -> None:
    rates = spot_rates(tiny_run)

    def spot(currency: str, day: date) -> Decimal:
        if currency == "USD":
            return Decimal(1)
        while (currency, day) not in rates:
            day -= timedelta(days=1)
        return rates[(currency, day)]

    events = effective_events(oracle, tiny_run, contracts)
    invoiced: dict[str, Decimal] = defaultdict(Decimal)
    collected: dict[str, Decimal] = defaultdict(Decimal)
    refunds: dict[str, Decimal] = defaultdict(Decimal)
    attempts: dict[str, int] = defaultdict(int)
    failed: dict[str, int] = defaultdict(int)
    latest_invoice: dict[str, tuple[tuple[str, int], dict[str, Any]]] = {}
    for event in events:
        obj = event["data"]["object"]
        if event["entity_type"] == "invoice":
            key = (event["occurred_at"], event["entity_version"])
            if (
                obj["invoice_id"] not in latest_invoice
                or key > latest_invoice[obj["invoice_id"]][0]
            ):
                latest_invoice[obj["invoice_id"]] = (key, obj)
        elif event["entity_type"] == "payment":
            month = obj["attempted_at"][:7] + "-01"
            attempts[month] += 1
            if obj["status"] == "succeeded":
                day = date.fromisoformat(obj["attempted_at"][:10])
                collected[month] += Decimal(obj["amount"]) / 100 * spot(obj["currency"], day)
            else:
                failed[month] += 1
        elif event["entity_type"] == "refund":
            day = date.fromisoformat(obj["refunded_at"][:10])
            refunds[obj["refunded_at"][:7] + "-01"] += (
                Decimal(obj["amount"]) / 100 * spot(obj["currency"], day)
            )
    for _, invoice in latest_invoice.values():
        if invoice["status"] != "void":
            day = date.fromisoformat(invoice["invoice_date"][:10])
            invoiced[invoice["invoice_date"][:7] + "-01"] += (
                Decimal(invoice["total"]) / 100 * spot(invoice["currency"], day)
            )

    for row in tiny_run.truth_rows("monthly_cash.csv"):
        month = row["month"]
        assert Decimal(row["invoiced_usd"]) == invoiced[month], month
        assert Decimal(row["collected_usd"]) == collected[month], month
        assert Decimal(row["refunds_usd"]) == refunds[month], month
    for row in tiny_run.truth_rows("payment_attempts_monthly.csv"):
        assert int(row["attempts"]) == attempts[row["month"]]
        assert int(row["failed_attempts"]) == failed[row["month"]]


def test_scenario_catalog_tags_known_behaviours(small_run: Run) -> None:
    tags = {row["scenario"] for row in small_run.truth_rows("scenario_catalog.csv")}
    for expected in (
        "trial_converted",
        "trial_expired",
        "upgrade_tier",
        "downgrade_seats",
        "cancel_at_period_end",
        "cancel_immediate",
        "payment_recovered",
        "involuntary_churn",
        "reactivated",
        "historical_correction",
        "crm_late",
    ):
        assert expected in tags
