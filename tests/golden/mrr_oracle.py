"""Independent replay oracle for month-end MRR (docs/specification.md sections 3.2 and 5).

Replays a landing directory the way the platform is specified to: manifest order, a file
registry that skips re-delivered paths, rejection of invalid JSON and contract violations,
the first delivered copy per event_id, exclusion of every event referenced by a
supersedes_event_id, and subscription state ordered by (occurred_at, entity_version).
MRR follows section 5.1 with plain Decimal division in a wide context. It shares no code with
srp.generator, so agreement with the generator's truth files is evidence, not tautology.
"""

from __future__ import annotations

import json
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta
from decimal import ROUND_HALF_UP, Decimal, localcontext
from pathlib import Path
from typing import Any

PLANNING_RATES = {
    "USD": Decimal("1.000000"),
    "EUR": Decimal("1.080000"),
    "GBP": Decimal("1.270000"),
}
SIX = Decimal("0.000001")
ZERO = Decimal("0")
Record = dict[str, Any]


def parse_ts(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)


def first_of_next_month(month: date) -> date:
    return date(month.year + month.month // 12, month.month % 12 + 1, 1)


def months_between(first: date, last: date) -> list[date]:
    months = []
    current = first.replace(day=1)
    while current <= last:
        months.append(current)
        current = first_of_next_month(current)
    return months


def load_billing_events(landing: Path, is_valid: Callable[[Record], bool]) -> list[Record]:
    """Effective (non-superseded, deduplicated, valid) billing events."""
    loaded_paths: set[str] = set()
    events: dict[str, Record] = {}
    manifest = landing / "_manifests" / "deliveries.jsonl"
    for entry_line in manifest.read_text(encoding="utf-8").splitlines():
        path = json.loads(entry_line)["path"]
        if not path.startswith("billing/events/") or path in loaded_paths:
            continue
        loaded_paths.add(path)
        for raw in (landing / path).read_text(encoding="utf-8").splitlines():
            try:
                record = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if not is_valid(record):
                continue
            events.setdefault(record["event_id"], record)
    superseded = {e["supersedes_event_id"] for e in events.values() if e["supersedes_event_id"]}
    return [event for event in events.values() if event["event_id"] not in superseded]


def item_mrr_usd(
    unit_amount: int, quantity: int, percent_off: int, interval: str, currency: str
) -> Decimal:
    months = 12 if interval == "year" else 1
    with localcontext() as context:
        context.prec = 50
        local = Decimal(unit_amount) * quantity * (100 - percent_off) / 100 / months / 100
        local = local.quantize(SIX, rounding=ROUND_HALF_UP)
        return (local * PLANNING_RATES[currency]).quantize(SIX, rounding=ROUND_HALF_UP)


def subscription_mrr(snapshot: Record | None, t_d: datetime) -> Decimal:
    if snapshot is None or snapshot["status"] not in ("active", "past_due"):
        return ZERO
    discount = snapshot["discount"]
    percent = 0
    if discount is not None:
        starts_before = parse_ts(discount["start"]) < t_d
        still_open = discount["end"] is None or parse_ts(discount["end"]) >= t_d
        if starts_before and still_open:
            percent = discount["percent_off"]
    total = ZERO
    for entry in snapshot["items"]:
        total += item_mrr_usd(
            entry["unit_amount"],
            entry["quantity"],
            percent,
            entry["billing_interval"],
            snapshot["currency"],
        )
    return total


@dataclass
class Replay:
    customer_created: dict[str, datetime]
    subscription_states: dict[str, list[tuple[datetime, int, Record]]]

    @classmethod
    def from_events(cls, events: list[Record]) -> Replay:
        created: dict[str, datetime] = {}
        states: dict[str, list[tuple[datetime, int, Record]]] = {}
        for event in events:
            occurred = parse_ts(event["occurred_at"])
            if event["event_type"] == "customer.created":
                created[event["entity_id"]] = occurred
            elif event["entity_type"] == "subscription":
                states.setdefault(event["entity_id"], []).append(
                    (occurred, event["entity_version"], event["data"]["object"])
                )
        for history in states.values():
            history.sort(key=lambda state: (state[0], state[1]))
        return cls(created, states)

    def state_before(self, subscription_id: str, t_d: datetime) -> Record | None:
        latest = None
        for occurred, _, snapshot in self.subscription_states[subscription_id]:
            if occurred >= t_d:
                break
            latest = snapshot
        return latest

    def customer_month_end_mrr(self, window_end: date) -> dict[str, list[tuple[date, Decimal]]]:
        horizon = datetime.combine(window_end + timedelta(days=1), datetime.min.time(), tzinfo=UTC)
        subs_by_customer: dict[str, list[str]] = {}
        for subscription_id, history in sorted(self.subscription_states.items()):
            subs_by_customer.setdefault(history[0][2]["customer_id"], []).append(subscription_id)
        result: dict[str, list[tuple[date, Decimal]]] = {}
        for customer_id in sorted(self.customer_created):
            rows = []
            for month in months_between(self.customer_created[customer_id].date(), window_end):
                next_month = first_of_next_month(month)
                t_d = min(datetime(next_month.year, next_month.month, 1, tzinfo=UTC), horizon)
                mrr = sum(
                    (
                        subscription_mrr(self.state_before(sid, t_d), t_d)
                        for sid in subs_by_customer.get(customer_id, [])
                    ),
                    ZERO,
                )
                rows.append((month, mrr))
            result[customer_id] = rows
        return result


def movements(
    customer_mrr: dict[str, list[tuple[date, Decimal]]],
) -> list[tuple[date, str, str, Decimal]]:
    """(month, customer_id, movement_type, amount) per section 5.2, months without one omitted."""
    rows = []
    for customer_id, series in customer_mrr.items():
        previous = ZERO
        had_mrr = False
        for month, current in series:
            if previous == 0 and current > 0:
                rows.append((month, customer_id, "reactivation" if had_mrr else "new", current))
            elif previous > 0 and current > previous:
                rows.append((month, customer_id, "expansion", current - previous))
            elif previous > 0 and 0 < current < previous:
                rows.append((month, customer_id, "contraction", previous - current))
            elif previous > 0 and current == 0:
                rows.append((month, customer_id, "churn", previous))
            had_mrr = had_mrr or current > 0
            previous = current
    return sorted(rows)


MOVEMENT_TYPES = ("new", "expansion", "contraction", "churn", "reactivation")


def monthly_summary(
    customer_mrr: dict[str, list[tuple[date, Decimal]]], months: list[date]
) -> list[dict[str, Any]]:
    closing_by_month = dict.fromkeys(months, ZERO)
    customers_by_month = dict.fromkeys(months, 0)
    for series in customer_mrr.values():
        for month, value in series:
            if month in closing_by_month:
                closing_by_month[month] += value
                customers_by_month[month] += 1 if value > 0 else 0
    totals = {month: dict.fromkeys(MOVEMENT_TYPES, ZERO) for month in months}
    for month, _, movement_type, amount in movements(customer_mrr):
        if month in totals:
            totals[month][movement_type] += amount
    summary = []
    opening = ZERO
    for month in months:
        summary.append(
            {
                "month": month,
                "opening": opening,
                **totals[month],
                "closing": closing_by_month[month],
                "customers": customers_by_month[month],
            }
        )
        opening = closing_by_month[month]
    return summary


def fmt(value: Decimal) -> str:
    return f"{value.quantize(SIX):f}"
