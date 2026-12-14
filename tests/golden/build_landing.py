"""Serialize the hand-specified golden scenarios into tests/golden/landing/.

Every date, quantity and amount below is chosen by hand and documented in README.md. This
script only turns those specifications into contract-shaped JSON/CSV (full snapshots,
entity versions, invoice sums) and lays the files out like the generator does. It does not
import srp.generator and it does not compute any expected MRR figure: the expected_*.csv
files are typed by hand from the arithmetic in README.md.

Usage: uv run python tests/golden/build_landing.py [output_dir]
"""

from __future__ import annotations

import copy
import csv
import io
import json
import shutil
import sys
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

JsonDict = dict[str, Any]
GOLDEN_DIR = Path(__file__).resolve().parent

PRICES = {
    # price_id: (plan_code, plan_name, tier, interval, currency, unit_amount)
    "price_starter_month_usd_v1": ("starter", "Starter", 1, "month", "USD", 1900),
    "price_growth_month_usd_v1": ("growth", "Growth", 2, "month", "USD", 4900),
    "price_scale_month_usd_v1": ("scale", "Scale", 3, "month", "USD", 9900),
    "price_premium_support_month_usd_v1": (
        "premium_support", "Premium Support", 0, "month", "USD", 29900,
    ),
    "price_growth_year_usd_v1": ("growth", "Growth", 2, "year", "USD", 49000),
    "price_growth_year_eur_v1": ("growth", "Growth", 2, "year", "EUR", 49000),
    "price_scale_month_eur_v1": ("scale", "Scale", 3, "month", "EUR", 9900),
    "price_starter_month_gbp_v1": ("starter", "Starter", 1, "month", "GBP", 1500),
}  # fmt: skip


def ts(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)


def iso(value: datetime | None) -> str | None:
    return None if value is None else value.strftime("%Y-%m-%dT%H:%M:%SZ")


def add_months(value: datetime, months: int) -> datetime:
    years, index = divmod(value.month - 1 + months, 12)
    return value.replace(year=value.year + years, month=index + 1)


@dataclass
class Event:
    envelope: JsonDict

    @property
    def event_id(self) -> str:
        return str(self.envelope["event_id"])

    @property
    def emitted_at(self) -> datetime:
        return ts(self.envelope["emitted_at"])

    def line(self) -> str:
        return json.dumps(self.envelope, separators=(",", ":"))


@dataclass
class Book:
    """Collects events and keeps per-entity versions."""

    events: list[Event] = field(default_factory=list)
    versions: dict[str, int] = field(default_factory=dict)
    counters: dict[str, int] = field(default_factory=dict)

    def next_id(self, prefix: str) -> str:
        self.counters[prefix] = self.counters.get(prefix, 0) + 1
        return f"{prefix}{self.counters[prefix]:04d}"

    def emit(
        self,
        event_type: str,
        entity_id: str,
        at: datetime,
        obj: JsonDict,
        event_prefix: str,
        previous: JsonDict | None = None,
    ) -> Event:
        self.versions[entity_id] = self.versions.get(entity_id, 0) + 1
        data: JsonDict = {"object": copy.deepcopy(obj)}
        if previous:
            data["previous_attributes"] = previous
        event = Event(
            {
                "event_id": self.next_id(event_prefix),
                "event_type": event_type,
                "schema_version": 1,
                "occurred_at": iso(at),
                "emitted_at": iso(at + timedelta(seconds=5)),
                "entity_type": event_type.split(".", maxsplit=1)[0],
                "entity_id": entity_id,
                "entity_version": self.versions[entity_id],
                "supersedes_event_id": None,
                "data": data,
            }
        )
        self.events.append(event)
        return event


def changed(before: JsonDict, after: JsonDict) -> JsonDict:
    return {key: before[key] for key in after if before.get(key) != after[key]}


def item(sub_id: str, seq: int, price_id: str, quantity: int) -> JsonDict:
    plan_code, _, _, interval, _, amount = PRICES[price_id]
    return {
        "item_id": f"si_{sub_id[4:]}_{seq}",
        "price_id": price_id,
        "plan_code": plan_code,
        "billing_interval": interval,
        "unit_amount": amount,
        "quantity": quantity,
    }


class Customer:
    def __init__(self, book: Book, number: int, currency: str, country: str, created: str) -> None:
        self.book = book
        self.number = number
        self.customer_id = f"cus_g{number:05d}"
        self.prefix = f"evt_g{number:02d}"
        self.currency = currency
        self.created_at = ts(created)
        self.obj = {
            "customer_id": self.customer_id,
            "crm_account_id": f"ACC-G{number:05d}",
            "email": f"billing+{self.customer_id}@example.com",
            "name": f"Golden Scenario {number:02d}",
            "currency": currency,
            "country_code": country,
            "created_at": created,
        }
        self.country = country
        book.emit("customer.created", self.customer_id, self.created_at, self.obj, self.prefix)
        self.invoice_seq = 0
        self.payment_seq = 0
        self.sub_seq = 0

    def subscription(self, start: str, items: list[tuple[str, int]], **extra: Any) -> Subscription:
        self.sub_seq += 1
        return Subscription(
            self, f"sub_g{self.number:02d}{self.sub_seq:03d}", ts(start), items, extra
        )


class Subscription:
    def __init__(
        self,
        customer: Customer,
        sub_id: str,
        start: datetime,
        items: list[tuple[str, int]],
        extra: dict[str, Any],
    ) -> None:
        self.customer = customer
        self.book = customer.book
        self.sub_id = sub_id
        self.anchor = start
        self.period_index = 0
        trial_days = int(extra.get("trial_days", 0))
        trial_end = start + timedelta(days=trial_days) if trial_days else None
        interval = PRICES[items[0][0]][3]
        self.interval_months = 12 if interval == "year" else 1
        self.obj: JsonDict = {
            "subscription_id": sub_id,
            "customer_id": customer.customer_id,
            "status": "trialing" if trial_end else "active",
            "currency": customer.currency,
            "items": [item(sub_id, seq, pid, qty) for seq, (pid, qty) in enumerate(items, start=1)],
            "discount": extra.get("discount"),
            "trial_start": iso(start) if trial_end else None,
            "trial_end": iso(trial_end),
            "current_period_start": iso(start),
            "current_period_end": iso(trial_end or add_months(start, self.interval_months)),
            "cancel_at_period_end": False,
            "canceled_at": None,
            "ended_at": None,
            "cancellation_reason": None,
            "start_date": iso(start),
            "created_at": iso(start),
        }
        self.book.emit("subscription.created", sub_id, start, self.obj, customer.prefix)

    def update(
        self, at: datetime, event_type: str = "subscription.updated", **changes: Any
    ) -> Event:
        before = copy.deepcopy(self.obj)
        self.obj.update(changes)
        return self.book.emit(
            event_type, self.sub_id, at, self.obj, self.customer.prefix, changed(before, self.obj)
        )

    def activate_after_trial(self, at: datetime) -> None:
        self.anchor = at
        self.update(
            at,
            status="active",
            current_period_start=iso(at),
            current_period_end=iso(add_months(at, self.interval_months)),
        )
        self.invoice(at + timedelta(seconds=1), "subscription_create", self.period_lines())

    def period_lines(self) -> list[JsonDict]:
        start = ts(self.obj["current_period_start"])
        discount = self.obj["discount"]
        percent = 0
        if (
            discount
            and ts(discount["start"]) <= start
            and (discount["end"] is None or start < ts(discount["end"]))
        ):
            percent = discount["percent_off"]
        lines = []
        for entry in self.obj["items"]:
            amount = entry["unit_amount"] * entry["quantity"]
            lines.append(
                {
                    "line_type": "subscription",
                    "price_id": entry["price_id"],
                    "plan_code": entry["plan_code"],
                    "quantity": entry["quantity"],
                    "amount": amount,
                    "discount_amount": amount * percent // 100,
                    "period_start": self.obj["current_period_start"],
                    "period_end": self.obj["current_period_end"],
                    "description": f"{entry['quantity']} x {PRICES[entry['price_id']][1]}",
                }
            )
        return lines

    def renew(
        self, at: str, new_items: list[tuple[str, int]] | None = None, failures: int = 0
    ) -> Invoice:
        self.period_index += 1
        when = ts(at)
        changes: JsonDict = {
            "current_period_start": iso(when),
            "current_period_end": iso(
                add_months(self.anchor, (self.period_index + 1) * self.interval_months)
            ),
        }
        if new_items is not None:
            changes["items"] = [
                item(self.sub_id, seq, pid, qty)
                for seq, (pid, qty) in enumerate(new_items, start=1)
            ]
        self.update(when, **changes)
        return self.invoice(
            when + timedelta(seconds=1), "subscription_cycle", self.period_lines(), failures
        )

    def invoice(
        self,
        at: datetime,
        reason: str,
        lines: list[JsonDict],
        failures: int = 0,
        recover: bool = True,
    ) -> Invoice:
        return Invoice(self, at, reason, lines, failures, recover)


class Invoice:
    RETRY_DAYS = (3, 5, 7)
    FAILURE_CODES = ("card_declined", "insufficient_funds", "expired_card", "card_declined")

    def __init__(
        self,
        sub: Subscription,
        at: datetime,
        reason: str,
        lines: list[JsonDict],
        failures: int,
        recover: bool,
    ) -> None:
        customer = sub.customer
        book = sub.book
        customer.invoice_seq += 1
        self.invoice_id = f"in_g{customer.number:02d}{customer.invoice_seq:03d}"
        numbered = []
        for index, line in enumerate(lines, start=1):
            numbered.append({"line_id": f"il_{self.invoice_id[3:]}_{index}", **line})
        subtotal = sum(line["amount"] for line in numbered)
        discount_total = sum(line["discount_amount"] for line in numbered)
        total = subtotal - discount_total
        first_attempt = at + timedelta(seconds=60)
        self.obj: JsonDict = {
            "invoice_id": self.invoice_id,
            "customer_id": customer.customer_id,
            "subscription_id": sub.sub_id,
            "currency": customer.currency,
            "status": "open",
            "billing_reason": reason,
            "invoice_date": iso(at),
            "due_date": iso(at),
            "period_start": numbered[0]["period_start"],
            "period_end": numbered[0]["period_end"],
            "lines": numbered,
            "subtotal": subtotal,
            "discount_total": discount_total,
            "total": total,
            "amount_paid": 0,
            "amount_remaining": total,
            "attempt_count": 0,
            "next_payment_attempt": iso(first_attempt),
        }
        book.emit("invoice.finalized", self.invoice_id, at, self.obj, customer.prefix)
        attempts = min(failures + 1, 4) if recover else 4
        for attempt in range(1, attempts + 1):
            when = (
                first_attempt
                if attempt == 1
                else first_attempt + timedelta(days=self.RETRY_DAYS[attempt - 2])
            )
            failed = attempt <= failures
            customer.payment_seq += 1
            payment = {
                "payment_id": f"py_g{customer.number:02d}{customer.payment_seq:03d}",
                "invoice_id": self.invoice_id,
                "customer_id": customer.customer_id,
                "amount": total,
                "currency": customer.currency,
                "status": "failed" if failed else "succeeded",
                "failure_code": self.FAILURE_CODES[attempt - 1] if failed else None,
                "attempt_number": attempt,
                "attempted_at": iso(when),
            }
            if not failed:
                self.payment = payment
            book.emit(
                "payment.failed" if failed else "payment.succeeded",
                payment["payment_id"],
                when,
                payment,
                customer.prefix,
            )
            before = copy.deepcopy(self.obj)
            self.obj["attempt_count"] = attempt
            if not failed:
                self.obj.update(
                    status="paid", amount_paid=total, amount_remaining=0, next_payment_attempt=None
                )
                book.emit(
                    "invoice.paid",
                    self.invoice_id,
                    when + timedelta(seconds=1),
                    self.obj,
                    customer.prefix,
                    changed(before, self.obj),
                )
                if sub.obj["status"] == "past_due":
                    sub.update(when + timedelta(seconds=2), status="active")
                return
            next_attempt = (
                None
                if attempt == 4
                else first_attempt + timedelta(days=self.RETRY_DAYS[attempt - 1])
            )
            self.obj["next_payment_attempt"] = iso(next_attempt)
            book.emit(
                "invoice.payment_failed",
                self.invoice_id,
                when + timedelta(seconds=1),
                self.obj,
                customer.prefix,
                changed(before, self.obj),
            )
            if sub.obj["status"] == "active":
                sub.update(when + timedelta(seconds=2), status="past_due")
            if attempt == 4:
                before = copy.deepcopy(self.obj)
                self.obj["status"] = "uncollectible"
                book.emit(
                    "invoice.marked_uncollectible",
                    self.invoice_id,
                    when + timedelta(seconds=2),
                    self.obj,
                    customer.prefix,
                    changed(before, self.obj),
                )
                ended = when + timedelta(seconds=3)
                sub.update(
                    ended,
                    "subscription.canceled",
                    status="canceled",
                    canceled_at=iso(ended),
                    ended_at=iso(ended),
                    cancellation_reason="payment_failed",
                )


def build_events() -> tuple[Book, dict[str, str]]:
    """Return the book of events and the event ids the delivery plan needs."""
    book = Book()
    for price_id, (plan_code, plan_name, tier, interval, currency, amount) in PRICES.items():
        book.emit(
            "price.created",
            price_id,
            ts("2024-01-01T00:00:00Z"),
            {
                "price_id": price_id,
                "product_id": f"prod_{plan_code}",
                "plan_code": plan_code,
                "plan_name": plan_name,
                "plan_tier": tier,
                "billing_interval": interval,
                "currency": currency,
                "unit_amount": amount,
                "active": True,
                "created_at": "2024-01-01T00:00:00Z",
            },
            "evt_gp",
        )
    marks: dict[str, str] = {}

    # g01 monthly new: starter x5 USD.
    c = Customer(book, 1, "USD", "US", "2024-02-10T09:00:00Z")
    s = c.subscription("2024-02-10T09:00:00Z", [("price_starter_month_usd_v1", 5)])
    s.invoice(ts("2024-02-10T09:00:01Z"), "subscription_create", s.period_lines())
    for month in range(3, 9):
        s.renew(f"2024-{month:02d}-10T09:00:00Z")

    # g02 annual normalization: growth annual x7 EUR (planning rate 1.08).
    c = Customer(book, 2, "EUR", "DE", "2024-01-15T12:00:00Z")
    s = c.subscription("2024-01-15T12:00:00Z", [("price_growth_year_eur_v1", 7)])
    s.invoice(ts("2024-01-15T12:00:01Z"), "subscription_create", s.period_lines())

    # g03 mid-cycle tier upgrade growth -> scale x4 on 2024-03-20 with proration.
    c = Customer(book, 3, "USD", "US", "2024-01-05T00:00:00Z")
    s = c.subscription("2024-01-05T00:00:00Z", [("price_growth_month_usd_v1", 4)])
    s.invoice(ts("2024-01-05T00:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-02-05T00:00:00Z")
    s.renew("2024-03-05T00:00:00Z")
    upgrade_at = ts("2024-03-20T00:00:00Z")
    s.update(upgrade_at, items=[item(s.sub_id, 1, "price_scale_month_usd_v1", 4)])
    s.invoice(
        upgrade_at + timedelta(seconds=1),
        "subscription_update",
        [
            {
                "line_type": "proration", "price_id": "price_growth_month_usd_v1",
                "plan_code": "growth", "quantity": 4, "amount": -10116, "discount_amount": 0,
                "period_start": "2024-03-20T00:00:00Z", "period_end": "2024-04-05T00:00:00Z",
                "description": "Unused time on 4 x Growth after 2024-03-20",
            },
            {
                "line_type": "proration", "price_id": "price_scale_month_usd_v1",
                "plan_code": "scale", "quantity": 4, "amount": 20439, "discount_amount": 0,
                "period_start": "2024-03-20T00:00:00Z", "period_end": "2024-04-05T00:00:00Z",
                "description": "Remaining time on 4 x Scale after 2024-03-20",
            },
        ],
    )  # fmt: skip
    for month in range(4, 9):
        s.renew(f"2024-{month:02d}-05T00:00:00Z")

    # g04 downgrade at period end: scale x10 + premium support -> scale x6 from 2024-05-01.
    c = Customer(book, 4, "USD", "CA", "2024-02-01T08:00:00Z")
    items = [("price_scale_month_usd_v1", 10), ("price_premium_support_month_usd_v1", 1)]
    s = c.subscription("2024-02-01T08:00:00Z", items)
    s.invoice(ts("2024-02-01T08:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-03-01T08:00:00Z")
    s.renew("2024-04-01T08:00:00Z")
    downgraded = [("price_scale_month_usd_v1", 6), ("price_premium_support_month_usd_v1", 1)]
    s.renew("2024-05-01T08:00:00Z", new_items=downgraded)
    for month in range(6, 9):
        s.renew(f"2024-{month:02d}-01T08:00:00Z")

    # g05 cancel at period end: starter x3 GBP, requested 2024-04-02, ends 2024-04-20.
    c = Customer(book, 5, "GBP", "GB", "2024-01-20T10:00:00Z")
    s = c.subscription("2024-01-20T10:00:00Z", [("price_starter_month_gbp_v1", 3)])
    s.invoice(ts("2024-01-20T10:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-02-20T10:00:00Z")
    s.renew("2024-03-20T10:00:00Z")
    s.update(
        ts("2024-04-02T15:30:00Z"),
        cancel_at_period_end=True,
        canceled_at="2024-04-02T15:30:00Z",
        cancellation_reason="customer_request",
    )
    s.update(
        ts("2024-04-20T10:00:00Z"),
        "subscription.canceled",
        status="canceled",
        ended_at="2024-04-20T10:00:00Z",
    )

    # g06 immediate cancel of an annual plan with a prorated refund on 2024-05-10.
    c = Customer(book, 6, "USD", "US", "2024-01-10T00:00:00Z")
    s = c.subscription("2024-01-10T00:00:00Z", [("price_growth_year_usd_v1", 2)])
    invoice = s.invoice(ts("2024-01-10T00:00:01Z"), "subscription_create", s.period_lines())
    cancel_at = "2024-05-10T00:00:00Z"
    s.update(
        ts(cancel_at),
        "subscription.canceled",
        status="canceled",
        canceled_at=cancel_at,
        ended_at=cancel_at,
        cancellation_reason="customer_request",
    )
    refund = {
        "refund_id": "re_g06001",
        "payment_id": invoice.payment["payment_id"],
        "invoice_id": invoice.invoice_id,
        "customer_id": c.customer_id,
        "amount": 65601,
        "currency": "USD",
        "reason": "subscription_canceled",
        "refunded_at": "2024-05-10T00:01:00Z",
    }
    book.emit("refund.created", "re_g06001", ts("2024-05-10T00:01:00Z"), refund, c.prefix)

    # g07 failed payment on the 2024-04-29 renewal, recovered on the first retry.
    c = Customer(book, 7, "USD", "US", "2024-03-29T00:00:00Z")
    s = c.subscription("2024-03-29T00:00:00Z", [("price_starter_month_usd_v1", 2)])
    s.invoice(ts("2024-03-29T00:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-04-29T00:00:00Z", failures=1)
    for month in range(5, 8):
        s.renew(f"2024-{month:02d}-29T00:00:00Z")

    # g08 involuntary churn: renewal on 2024-05-25 fails four times, canceled 2024-06-01.
    c = Customer(book, 8, "USD", "US", "2024-01-25T00:00:00Z")
    s = c.subscription("2024-01-25T00:00:00Z", [("price_growth_month_usd_v1", 3)])
    s.invoice(ts("2024-01-25T00:00:01Z"), "subscription_create", s.period_lines())
    for month in range(2, 5):
        s.renew(f"2024-{month:02d}-25T00:00:00Z")
    s.period_index += 1
    s.update(
        ts("2024-05-25T00:00:00Z"),
        current_period_start="2024-05-25T00:00:00Z",
        current_period_end="2024-06-25T00:00:00Z",
    )
    s.invoice(
        ts("2024-05-25T00:00:01Z"),
        "subscription_cycle",
        s.period_lines(),
        failures=4,
        recover=False,
    )

    # g09 churn on 2024-03-15 (immediate, monthly: no refund), new subscription 2024-06-03.
    c = Customer(book, 9, "USD", "US", "2024-01-08T00:00:00Z")
    s = c.subscription("2024-01-08T00:00:00Z", [("price_starter_month_usd_v1", 4)])
    s.invoice(ts("2024-01-08T00:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-02-08T00:00:00Z")
    s.renew("2024-03-08T00:00:00Z")
    s.update(
        ts("2024-03-15T14:00:00Z"),
        "subscription.canceled",
        status="canceled",
        canceled_at="2024-03-15T14:00:00Z",
        ended_at="2024-03-15T14:00:00Z",
        cancellation_reason="customer_request",
    )
    s = c.subscription("2024-06-03T00:00:00Z", [("price_starter_month_usd_v1", 6)])
    s.invoice(ts("2024-06-03T00:00:01Z"), "subscription_create", s.period_lines())
    s.renew("2024-07-03T00:00:00Z")
    s.renew("2024-08-03T00:00:00Z")

    # g10 WELCOME20 from 2024-03-01 to 2024-06-01 on growth x5: expansion when it expires.
    c = Customer(book, 10, "USD", "US", "2024-03-01T00:00:00Z")
    welcome = {
        "coupon_id": "WELCOME20", "percent_off": 20, "duration": "repeating",
        "duration_in_months": 3, "start": "2024-03-01T00:00:00Z", "end": "2024-06-01T00:00:00Z",
    }  # fmt: skip
    s = c.subscription("2024-03-01T00:00:00Z", [("price_growth_month_usd_v1", 5)], discount=welcome)
    s.invoice(ts("2024-03-01T00:00:01Z"), "subscription_create", s.period_lines())
    for month in range(4, 9):
        s.renew(f"2024-{month:02d}-01T00:00:00Z")

    # g11 duplicate + late file + historical correction: scale x8 EUR, upgraded to x10 on
    # 2024-04-18; the original upgrade event wrongly said x12 and is superseded later.
    c = Customer(book, 11, "EUR", "FR", "2024-02-14T00:00:00Z")
    s = c.subscription("2024-02-14T00:00:00Z", [("price_scale_month_eur_v1", 8)])
    marks["g11_created"] = book.events[-1].event_id
    s.invoice(ts("2024-02-14T00:00:01Z"), "subscription_create", s.period_lines())
    march = s.renew("2024-03-14T00:00:00Z")
    marks["g11_march_paid"] = next(
        e.event_id
        for e in reversed(book.events)
        if e.envelope["event_type"] == "invoice.paid"
        and e.envelope["entity_id"] == march.invoice_id
    )
    s.renew("2024-04-14T00:00:00Z")
    upgrade_at = ts("2024-04-18T00:00:00Z")
    wrong = s.update(upgrade_at, items=[item(s.sub_id, 1, "price_scale_month_eur_v1", 12)])
    marks["g11_wrong"] = wrong.event_id
    s.obj["items"] = [item(s.sub_id, 1, "price_scale_month_eur_v1", 10)]
    correction = copy.deepcopy(wrong.envelope)
    correction["event_id"] = book.next_id(c.prefix)
    correction["supersedes_event_id"] = wrong.event_id
    correction["emitted_at"] = "2024-05-20T09:00:00Z"
    correction["data"]["object"] = copy.deepcopy(s.obj)
    correction["data"]["previous_attributes"] = {
        "items": [item(s.sub_id, 1, "price_scale_month_eur_v1", 8)]
    }
    book.events.append(Event(correction))
    marks["g11_correction"] = correction["event_id"]
    s.invoice(
        upgrade_at + timedelta(seconds=1),
        "subscription_update",
        [
            {
                "line_type": "proration", "price_id": "price_scale_month_eur_v1",
                "plan_code": "scale", "quantity": 8, "amount": -68640, "discount_amount": 0,
                "period_start": "2024-04-18T00:00:00Z", "period_end": "2024-05-14T00:00:00Z",
                "description": "Unused time on 8 x Scale after 2024-04-18",
            },
            {
                "line_type": "proration", "price_id": "price_scale_month_eur_v1",
                "plan_code": "scale", "quantity": 10, "amount": 85800, "discount_amount": 0,
                "period_start": "2024-04-18T00:00:00Z", "period_end": "2024-05-14T00:00:00Z",
                "description": "Remaining time on 10 x Scale after 2024-04-18",
            },
        ],
    )  # fmt: skip
    for month in range(5, 9):
        s.renew(f"2024-{month:02d}-14T00:00:00Z")

    # g12 14-day trial from 2024-04-22, converts to starter x1 on 2024-05-06.
    c = Customer(book, 12, "USD", "US", "2024-04-22T00:00:00Z")
    s = c.subscription("2024-04-22T00:00:00Z", [("price_starter_month_usd_v1", 1)], trial_days=14)
    s.activate_after_trial(ts("2024-05-06T00:00:00Z"))
    for month in range(6, 9):
        s.renew(f"2024-{month:02d}-06T00:00:00Z")
    return book, marks


@dataclass
class File:
    source: str
    prefix: str
    name: str
    delivered_at: datetime
    lines: list[str]

    @property
    def path(self) -> str:
        return f"{self.prefix}/date={self.delivered_at.date().isoformat()}/{self.name}"


def billing_files(book: Book, marks: dict[str, str]) -> list[File]:
    by_day: dict[str, list[Event]] = {}
    for event in book.events:
        by_day.setdefault(event.emitted_at.date().isoformat(), []).append(event)
    files = []
    for day in sorted(by_day):
        events = sorted(by_day[day], key=lambda e: (e.emitted_at, e.event_id))
        delivered = ts(f"{day}T00:10:00Z") + timedelta(days=1)
        name = f"billing_events_{delivered:%Y%m%dT%H%M%S}Z_000.jsonl"
        lines = [event.line() for event in events]
        if any(event.event_id == marks["g11_wrong"] for event in events):
            # Late file: delivered 15 days after the events were emitted.
            delivered = ts("2024-05-03T00:10:00Z")
        files.append(File("billing", "billing/events", name, delivered, lines))
    lookup = {event.event_id: event for event in book.events}
    created_line = lookup[marks["g11_created"]].line()
    created_file = next(i for i, f in enumerate(files) if created_line in f.lines)
    files[created_file + 1].lines.insert(0, created_line)
    paid_line = lookup[marks["g11_march_paid"]].line()
    paid_file = next(f for f in files if paid_line in f.lines)
    paid_file.lines.append(paid_line)
    return files


def csv_text(header: list[str], rows: list[list[str]]) -> str:
    buffer = io.StringIO()
    writer = csv.writer(buffer, lineterminator="\n")
    writer.writerow(header)
    writer.writerows(rows)
    return buffer.getvalue()


CRM_HEADER = [
    "account_id", "account_name", "billing_customer_id", "segment", "industry", "country_code",
    "region", "owner_email", "employee_band", "is_deleted", "modified_at",
]  # fmt: skip
CRM_ACCOUNTS = [
    # number, created, country, region, segment
    (1, "2024-02-10T09:00:00Z", "US", "NA", "SMB"),
    (2, "2024-01-15T12:00:00Z", "DE", "EMEA", "SMB"),
    (3, "2024-01-05T00:00:00Z", "US", "NA", "SMB"),
    (4, "2024-02-01T08:00:00Z", "CA", "NA", "MID_MARKET"),
    (5, "2024-01-20T10:00:00Z", "GB", "EMEA", "SMB"),
    (6, "2024-01-10T00:00:00Z", "US", "NA", "SMB"),
    (7, "2024-03-29T00:00:00Z", "US", "NA", "SMB"),
    (8, "2024-01-25T00:00:00Z", "US", "NA", "SMB"),
    (9, "2024-01-08T00:00:00Z", "US", "NA", "SMB"),
    (10, "2024-03-01T00:00:00Z", "US", "NA", "SMB"),
    (11, "2024-02-14T00:00:00Z", "FR", "EMEA", "MID_MARKET"),
    (12, "2024-04-22T00:00:00Z", "US", "NA", "SMB"),
]


def crm_files() -> list[File]:
    rows_by_day: dict[str, list[list[str]]] = {}
    for number, created, country, region, segment in CRM_ACCOUNTS:
        row = [
            f"ACC-G{number:05d}", f"Golden Scenario {number:02d}", f"cus_g{number:05d}", segment,
            "Software", country, region, "account.owner01@example.com", "11-50", "false", created,
        ]  # fmt: skip
        rows_by_day.setdefault(created[:10], []).append(row)
    # Segment change for g04 (MID_MARKET -> ENTERPRISE) on 2024-06-10.
    rows_by_day.setdefault("2024-06-10", []).append(
        [
            "ACC-G00004", "Golden Scenario 04", "cus_g00004", "ENTERPRISE", "Software", "CA",
            "NA", "account.owner01@example.com", "1001-5000", "false", "2024-06-10T11:00:00Z",
        ]
    )  # fmt: skip
    files = []
    for day in sorted(rows_by_day):
        delivered = ts(f"{day}T02:00:00Z") + timedelta(days=1)
        name = f"crm_accounts_{day.replace('-', '')}.csv"
        text = csv_text(CRM_HEADER, sorted(rows_by_day[day]))
        files.append(File("crm", "crm/accounts", name, delivered, text.splitlines()))
    return files


FX_RATES = [
    # rate_date (first business day of each month), EUR, GBP
    ("2024-01-01", "1.090000", "1.270000"),
    ("2024-02-01", "1.080000", "1.260000"),
    ("2024-03-01", "1.085000", "1.265000"),
    ("2024-04-01", "1.075000", "1.255000"),
    ("2024-05-01", "1.070000", "1.250000"),
    ("2024-06-03", "1.085000", "1.275000"),
    ("2024-07-01", "1.075000", "1.265000"),
    ("2024-08-01", "1.080000", "1.280000"),
]


def fx_files() -> list[File]:
    files = []
    for rate_date, eur, gbp in FX_RATES:
        published = f"{rate_date}T16:00:00Z"
        rows = [[rate_date, "EUR", eur, published], [rate_date, "GBP", gbp, published]]
        if rate_date == "2024-03-01":
            # Restatement of the 2024-02-01 EUR rate (originally 1.080000).
            rows.append(["2024-02-01", "EUR", "1.081000", published])
        text = csv_text(["rate_date", "currency", "rate_to_usd", "published_at"], rows)
        delivered = ts(published) + timedelta(minutes=30)
        name = f"fx_rates_{rate_date.replace('-', '')}.csv"
        files.append(File("fx", "fx/rates", name, delivered, text.splitlines()))
    return files


def usage_files() -> list[File]:
    def usage(event_id: str, name: str, occurred: str, customer: str, user: str) -> str:
        record = {
            "event_id": event_id,
            "event_name": name,
            "occurred_at": occurred,
            "received_at": occurred,
            "customer_id": customer,
            "user_id": user,
            "properties": {
                "feature": "auth" if name == "login" else "reports",
                "duration_ms": 1200,
                "client": {"platform": "web", "app_version": "4.13.0"},
            },
        }
        return json.dumps(record, separators=(",", ":"))

    first = usage(
        "use_g000000000000001", "login", "2024-08-20T10:05:00Z", "cus_g00001", "usr_g00001_01"
    )
    lines = [
        first,
        usage(
            "use_g000000000000002",
            "report_created",
            "2024-08-20T10:07:00Z",
            "cus_g00001",
            "usr_g00001_01",
        ),
        usage(
            "use_g000000000000003", "login", "2024-08-20T10:30:00Z", "cus_g00003", "usr_g00003_02"
        ),
        first,  # SDK retry: identical duplicate
    ]
    delivered = ts("2024-08-20T11:05:00Z")
    return [File("usage", "product/usage", "usage_events_20240820T10Z_000.jsonl", delivered, lines)]


def build(output: Path) -> None:
    book, marks = build_events()
    files = billing_files(book, marks) + crm_files() + fx_files() + usage_files()
    if output.exists():
        shutil.rmtree(output)
    manifest = []
    for file in files:
        target = output / file.path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("".join(f"{line}\n" for line in file.lines), encoding="utf-8")
        records = len(file.lines) - (1 if file.source in ("crm", "fx") else 0)
        manifest.append((file.delivered_at, file.path, records, file.source))
    manifest.sort()
    lines = [
        json.dumps(
            {"path": path, "delivered_at": iso(when), "source": source, "records": records},
            separators=(",", ":"),
        )
        for when, path, records, source in manifest
    ]
    (output / "_manifests").mkdir(parents=True, exist_ok=True)
    (output / "_manifests" / "deliveries.jsonl").write_text(
        "".join(f"{line}\n" for line in lines), encoding="utf-8"
    )


if __name__ == "__main__":
    build(Path(sys.argv[1]) if len(sys.argv) > 1 else GOLDEN_DIR / "landing")
