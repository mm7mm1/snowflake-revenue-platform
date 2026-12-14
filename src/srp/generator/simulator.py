"""Deterministic business simulation (docs/specification.md section 6).

A single discrete-event loop owns all business decisions. Actions are processed in
(timestamp, insertion sequence) order and every random draw comes from one random.Random
seeded from the configuration, so a seed and a config fully determine the event stream.
The simulation records each subscription state it emits (SubscriptionState) so that ground
truth is computed from simulation state, not by re-reading the emitted JSON.
"""

from __future__ import annotations

import heapq
import random
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta
from typing import Final

from srp.generator.catalog import (
    BASE_PLANS_BY_TIER,
    COUPONS,
    INTERVAL_MONTHS,
    PLAN_WEIGHTS,
    PLANS,
    SEAT_RANGES,
    price_id,
    unit_amount,
)
from srp.generator.config import CURRENCIES, GeneratorConfig
from srp.generator.model import (
    BillingEvent,
    CrmVersion,
    Customer,
    Discount,
    Invoice,
    InvoiceLine,
    Item,
    JsonDict,
    MrrItem,
    Payment,
    Price,
    Refund,
    Subscription,
    SubscriptionState,
    diff_attributes,
)
from srp.generator.money import round_half_up_div
from srp.generator.timeutil import ONE_DAY, add_months, day_start, iso, seconds_between

ADJECTIVES: Final = (
    "Amber", "Birch", "Bright", "Cedar", "Clear", "Copper", "Crimson", "Delta", "Eastern",
    "Fern", "Golden", "Granite", "Harbor", "Iron", "Juniper", "Linen", "Lunar", "Maple",
    "Meadow", "Misty", "Northern", "Oak", "Opal", "Pine", "Quiet", "Silver", "Slate",
    "Solar", "Stone", "Summit", "Swift", "Teal", "Tidal", "Upland", "Willow",
)  # fmt: skip
NOUNS: Final = (
    "Analytics", "Bakery", "Biotech", "Cartography", "Clinics", "Consulting", "Data",
    "Designs", "Dynamics", "Foods", "Freight", "Games", "Health", "Instruments", "Labs",
    "Learning", "Logistics", "Media", "Metrics", "Mobility", "Networks", "Optics",
    "Partners", "Robotics", "Software", "Studios", "Systems", "Textiles", "Travel", "Works",
)  # fmt: skip
INDUSTRIES: Final = (
    "Software", "Healthcare", "Financial Services", "Retail", "Manufacturing", "Education",
    "Media", "Logistics", "Hospitality", "Energy",
)  # fmt: skip
CURRENCY_WEIGHTS: Final = (("USD", 60), ("EUR", 25), ("GBP", 15))
COUNTRY_WEIGHTS: Final = {
    "USD": (("US", 60), ("CA", 10), ("AU", 10), ("SG", 6), ("BR", 7), ("MX", 7)),
    "EUR": (("DE", 30), ("FR", 25), ("NL", 15), ("ES", 15), ("IE", 8), ("IT", 7)),
    "GBP": (("GB", 100),),
}
REGION_OF_COUNTRY: Final = {
    "US": "NA", "CA": "NA", "AU": "APAC", "SG": "APAC", "BR": "LATAM", "MX": "LATAM",
    "DE": "EMEA", "FR": "EMEA", "NL": "EMEA", "ES": "EMEA", "IE": "EMEA", "IT": "EMEA",
    "GB": "EMEA",
}  # fmt: skip
EMPLOYEE_BANDS: Final = {
    "SMB": ("1-10", "11-50"),
    "MID_MARKET": ("51-200", "201-1000"),
    "ENTERPRISE": ("1001-5000", "5001+"),
}
FAILURE_CODES: Final = (("card_declined", 50), ("insufficient_funds", 35), ("expired_card", 15))
MAX_ATTEMPTS: Final = 4
# Reviews (upgrade/downgrade/cancel decisions) are skipped close to the period end so that
# dunning (at most 7 days after the first attempt) never overlaps the next renewal.
REVIEW_BLACKOUT_SECONDS: Final = 8 * 86_400
SECOND: Final = timedelta(seconds=1)
LIVE_STATUSES: Final = ("trialing", "active", "past_due")


@dataclass(frozen=True)
class _Action:
    kind: str
    key: str = ""
    number: int = 0


@dataclass(frozen=True)
class _Line:
    line_type: str
    price_id: str
    plan_code: str
    quantity: int
    amount: int
    discount_amount: int
    period_start: datetime
    period_end: datetime
    description: str


@dataclass
class SimulationResult:
    config: GeneratorConfig
    window_start: datetime
    horizon: datetime
    events: list[BillingEvent]
    prices: dict[str, Price]
    customers: dict[str, Customer]
    subscriptions: dict[str, Subscription]
    customer_subscriptions: dict[str, list[str]]
    invoices: dict[str, Invoice]
    payments: dict[str, Payment]
    refunds: list[Refund]
    sub_history: dict[str, list[SubscriptionState]]
    crm_versions: list[CrmVersion]
    scenarios: dict[str, set[str]] = field(default_factory=dict)


def weighted_choice(rng: random.Random, pairs: tuple[tuple[str, int], ...]) -> str:
    total = sum(weight for _, weight in pairs)
    point = rng.randrange(total)
    for value, weight in pairs:
        if point < weight:
            return value
        point -= weight
    raise AssertionError("unreachable")


def _segment_for(plan_code: str, quantity: int) -> str:
    if plan_code == "enterprise":
        return "ENTERPRISE"
    if plan_code == "scale" or (plan_code == "growth" and quantity >= 10):
        return "MID_MARKET"
    return "SMB"


class Simulator:
    def __init__(self, config: GeneratorConfig) -> None:
        self.cfg = config
        self.rates = config.business
        self.rng = random.Random(f"srp:{config.seed}:business")
        self.window_start = day_start(config.start)
        self.horizon = day_start(config.end) + ONE_DAY
        self.schema_change_at = day_start(config.schema_change_date)
        self.growth_change_at = day_start(config.growth_price_change_date)
        self._queue: list[tuple[datetime, int, _Action]] = []
        self._seq = 0
        self._counters: dict[str, int] = {}
        self._versions: dict[str, int] = {}
        self._last_at: dict[str, datetime] = {}
        self._event_ids: set[str] = set()
        self._initial_segment: dict[str, str] = {}
        self.events: list[BillingEvent] = []
        self.prices: dict[str, Price] = {}
        self.customers: dict[str, Customer] = {}
        self.subscriptions: dict[str, Subscription] = {}
        self.customer_subscriptions: dict[str, list[str]] = {}
        self.invoices: dict[str, Invoice] = {}
        self.payments: dict[str, Payment] = {}
        self.refunds: list[Refund] = []
        self.refunded: dict[str, int] = {}
        self.sub_history: dict[str, list[SubscriptionState]] = {}
        self.crm_rows: dict[str, dict[str, str]] = {}
        self.crm_versions: list[CrmVersion] = []
        self.scenarios: dict[str, set[str]] = {}

    # ------------------------------------------------------------------ loop

    def run(self) -> SimulationResult:
        self._create_prices()
        if self.window_start < self.growth_change_at < self.horizon:
            self._schedule(self.growth_change_at, _Action("price_change"))
        window_seconds = seconds_between(self.window_start, self.horizon)
        arrivals = sorted(
            self.rng.randrange(window_seconds) for _ in range(self.cfg.profile.customers)
        )
        for number, offset in enumerate(arrivals, start=1):
            self._schedule(
                self.window_start + timedelta(seconds=offset), _Action("arrive", number=number)
            )
        while self._queue:
            when, _, action = heapq.heappop(self._queue)
            self._dispatch(when, action)
        return SimulationResult(
            config=self.cfg,
            window_start=self.window_start,
            horizon=self.horizon,
            events=self.events,
            prices=self.prices,
            customers=self.customers,
            subscriptions=self.subscriptions,
            customer_subscriptions=self.customer_subscriptions,
            invoices=self.invoices,
            payments=self.payments,
            refunds=self.refunds,
            sub_history=self.sub_history,
            crm_versions=self.crm_versions,
            scenarios=self.scenarios,
        )

    def _schedule(self, when: datetime, action: _Action) -> None:
        if when < self.horizon:
            self._seq += 1
            heapq.heappush(self._queue, (when, self._seq, action))

    def _dispatch(self, now: datetime, action: _Action) -> None:
        handlers = {
            "arrive": lambda: self._arrive(now, action.number),
            "price_change": lambda: self._price_change(now),
            "trial_end": lambda: self._trial_end(now, action.key),
            "renew": lambda: self._renew(now, action.key, action.number),
            "review": lambda: self._review(now, action.key, action.number),
            "attempt": lambda: self._attempt(now, action.key, action.number),
            "dunning_cancel": lambda: self._dunning_cancel(now, action.key, action.number),
            "partial_refund": lambda: self._partial_refund(now, action.key, action.number),
            "reactivate": lambda: self._reactivate(now, action.key),
            "crm_create": lambda: self._crm_create_late(now, action.key),
            "segment_change": lambda: self._segment_change(now, action.key),
            "crm_delete": lambda: self._crm_delete(now, action.key),
        }
        handlers[action.kind]()

    # ------------------------------------------------------------- emission

    def _next(self, counter: str) -> int:
        value = self._counters.get(counter, 0) + 1
        self._counters[counter] = value
        return value

    def _new_event_id(self) -> str:
        while True:
            event_id = f"evt_{self.rng.getrandbits(64):016x}"
            if event_id not in self._event_ids:
                self._event_ids.add(event_id)
                return event_id

    def _tag(self, customer_id: str, tag: str) -> None:
        self.scenarios.setdefault(customer_id, set()).add(tag)

    def _emit(
        self,
        event_type: str,
        entity_id: str,
        at: datetime,
        obj: JsonDict,
        *,
        previous: JsonDict | None = None,
        v2_extras: JsonDict | None = None,
        region: str = "us-east",
        customer_id: str | None = None,
    ) -> BillingEvent | None:
        if at >= self.horizon:
            # The provider has not emitted it yet at as_of; state after the window is unknown.
            return None
        last = self._last_at.get(entity_id)
        if last is not None and at <= last:
            raise RuntimeError(
                f"non-increasing occurred_at for {entity_id}: {iso(at)} after {iso(last)}"
            )
        version = self._versions.get(entity_id, 0) + 1
        self._versions[entity_id] = version
        self._last_at[entity_id] = at
        event = BillingEvent(
            event_id=self._new_event_id(),
            event_type=event_type,
            occurred_at=at,
            emitted_at=at + timedelta(seconds=self.rng.randint(0, 30)),
            entity_id=entity_id,
            entity_version=version,
            obj=obj,
            previous_attributes=previous or None,
            v2_object_extras=v2_extras or {},
            source_region=region,
            schema_change_at=self.schema_change_at,
            customer_id=customer_id,
        )
        self.events.append(event)
        return event

    def _region(self, customer_id: str) -> str:
        return self.customers[customer_id].source_region

    def _emit_customer(
        self, customer: Customer, event_type: str, at: datetime, before: JsonDict | None
    ) -> None:
        obj = customer.to_object()
        self._emit(
            event_type,
            customer.customer_id,
            at,
            obj,
            previous=None if before is None else diff_attributes(before, obj),
            region=customer.source_region,
            customer_id=customer.customer_id,
        )

    def _emit_subscription(
        self, sub: Subscription, event_type: str, at: datetime, before: JsonDict | None
    ) -> None:
        obj = sub.to_object()
        event = self._emit(
            event_type,
            sub.subscription_id,
            at,
            obj,
            previous=None if before is None else diff_attributes(before, obj),
            v2_extras=sub.v2_extras(),
            region=self._region(sub.customer_id),
            customer_id=sub.customer_id,
        )
        if event is None:
            return
        discount = sub.discount
        self.sub_history.setdefault(sub.subscription_id, []).append(
            SubscriptionState(
                occurred_at=at,
                entity_version=event.entity_version,
                customer_id=sub.customer_id,
                status=sub.status,
                currency=sub.currency,
                items=tuple(
                    MrrItem(item.unit_amount, item.quantity, INTERVAL_MONTHS[item.billing_interval])
                    for item in sub.items
                ),
                percent_off=0 if discount is None else discount.percent_off,
                discount_start=None if discount is None else discount.start,
                discount_end=None if discount is None else discount.end,
            )
        )

    def _emit_invoice(
        self, inv: Invoice, event_type: str, at: datetime, before: JsonDict | None
    ) -> None:
        obj = inv.to_object()
        self._emit(
            event_type,
            inv.invoice_id,
            at,
            obj,
            previous=None if before is None else diff_attributes(before, obj),
            v2_extras={"tax_behavior": "exclusive"},
            region=self._region(inv.customer_id),
            customer_id=inv.customer_id,
        )

    # --------------------------------------------------------------- prices

    def _price_version(self, plan_code: str, at: datetime) -> int:
        return 2 if plan_code == "growth" and at >= self.growth_change_at else 1

    def _new_price(
        self, plan_code: str, interval: str, currency: str, version: int, at: datetime
    ) -> Price:
        plan = PLANS[plan_code]
        return Price(
            price_id=price_id(plan_code, interval, currency, version),
            product_id=f"prod_{plan_code}",
            plan_code=plan_code,
            plan_name=plan.name,
            plan_tier=plan.tier,
            billing_interval=interval,
            currency=currency,
            unit_amount=unit_amount(plan_code, interval, currency, version),
            active=True,
            created_at=at,
            version=version,
        )

    def _create_prices(self) -> None:
        at = self.window_start
        change_passed = self.growth_change_at <= at
        for plan in PLANS.values():
            for interval in plan.intervals:
                for currency in CURRENCIES:
                    versions = (1, 2) if plan.code == "growth" and change_passed else (1,)
                    for version in versions:
                        price = self._new_price(plan.code, interval, currency, version, at)
                        if plan.code == "growth" and change_passed and version == 1:
                            price.active = False
                        self.prices[price.price_id] = price
                        self._emit("price.created", price.price_id, at, price.to_object())

    def _price_change(self, now: datetime) -> None:
        plan = PLANS["growth"]
        for interval in plan.intervals:
            for currency in CURRENCIES:
                new = self._new_price("growth", interval, currency, 2, now)
                self.prices[new.price_id] = new
                self._emit("price.created", new.price_id, now, new.to_object())
                old = self.prices[price_id("growth", interval, currency, 1)]
                before = old.to_object()
                old.active = False
                after = old.to_object()
                self._emit(
                    "price.updated",
                    old.price_id,
                    now + SECOND,
                    after,
                    previous=diff_attributes(before, after),
                )

    def _item(
        self,
        *,
        sub_id: str,
        seq: int,
        plan_code: str,
        interval: str,
        currency: str,
        quantity: int,
        at: datetime,
    ) -> Item:
        version = self._price_version(plan_code, at)
        return Item(
            item_id=f"si_{sub_id[4:]}_{seq}",
            price_id=price_id(plan_code, interval, currency, version),
            plan_code=plan_code,
            billing_interval=interval,
            unit_amount=unit_amount(plan_code, interval, currency, version),
            quantity=quantity,
        )

    def _repriced(self, item: Item, plan_code: str, currency: str, at: datetime) -> Item:
        version = self._price_version(plan_code, at)
        return replace(
            item,
            price_id=price_id(plan_code, item.billing_interval, currency, version),
            plan_code=plan_code,
            unit_amount=unit_amount(plan_code, item.billing_interval, currency, version),
        )

    # ------------------------------------------------------------ customers

    def _arrive(self, now: datetime, number: int) -> None:
        rng = self.rng
        customer_id = f"cus_{number:06d}"
        account_id = f"ACC-{number:06d}"
        currency = weighted_choice(rng, CURRENCY_WEIGHTS)
        country = weighted_choice(rng, COUNTRY_WEIGHTS[currency])
        late_crm = rng.random() < self.rates.late_crm_share
        customer = Customer(
            customer_id=customer_id,
            crm_account_id=None if late_crm else account_id,
            email=f"billing+{customer_id}@example.com",
            name=f"{rng.choice(ADJECTIVES)} {rng.choice(NOUNS)} {number:04d}",
            currency=currency,
            country_code=country,
            region=REGION_OF_COUNTRY[country],
            created_at=now,
            planned_crm_account_id=account_id,
        )
        self.customers[customer_id] = customer
        self.customer_subscriptions[customer_id] = []
        self._tag(customer_id, f"currency_{currency.lower()}")
        self._emit_customer(customer, "customer.created", now, None)

        sub = self._create_subscription(
            customer, now + timedelta(seconds=rng.randint(5, 120)), True
        )
        base = sub.items[0]
        self._initial_segment[customer_id] = _segment_for(base.plan_code, base.quantity)
        if late_crm:
            self._tag(customer_id, "crm_late")
            delay = timedelta(days=rng.randint(1, 5), seconds=rng.randint(0, 86_399))
            self._schedule(now + delay, _Action("crm_create", customer_id))
        else:
            self._crm_write(customer, now, self._new_crm_row(customer))
        if rng.random() < self.rates.segment_change_share:
            delay = timedelta(days=rng.randint(30, 400), seconds=rng.randint(0, 86_399))
            self._schedule(now + delay, _Action("segment_change", customer_id))

    def _new_crm_row(self, customer: Customer) -> dict[str, str]:
        segment = self._initial_segment[customer.customer_id]
        return {
            "account_id": customer.planned_crm_account_id,
            "account_name": customer.name,
            "billing_customer_id": customer.customer_id,
            "segment": segment,
            "industry": self.rng.choice(INDUSTRIES),
            "country_code": customer.country_code,
            "region": customer.region,
            "owner_email": f"account.owner{self.rng.randint(1, 12):02d}@example.com",
            "employee_band": self.rng.choice(EMPLOYEE_BANDS[segment]),
            "is_deleted": "false",
        }

    def _crm_write(self, customer: Customer, at: datetime, row: dict[str, str]) -> None:
        if at >= self.horizon:
            return
        stamped = dict(row)
        stamped["modified_at"] = iso(at)
        self.crm_rows[customer.planned_crm_account_id] = stamped
        self.crm_versions.append(CrmVersion(at, stamped))

    def _crm_create_late(self, now: datetime, customer_id: str) -> None:
        customer = self.customers[customer_id]
        self._crm_write(customer, now, self._new_crm_row(customer))
        before = customer.to_object()
        customer.crm_account_id = customer.planned_crm_account_id
        self._emit_customer(
            customer,
            "customer.updated",
            now + timedelta(seconds=self.rng.randint(60, 3_600)),
            before,
        )

    def _segment_change(self, now: datetime, customer_id: str) -> None:
        customer = self.customers[customer_id]
        row = self.crm_rows.get(customer.planned_crm_account_id)
        if row is None or row["is_deleted"] == "true":
            return
        current = row["segment"]
        if current in ("SMB", "ENTERPRISE"):
            new_segment = "MID_MARKET"
        else:
            new_segment = self.rng.choice(("SMB", "ENTERPRISE"))
        updated = dict(row)
        updated["segment"] = new_segment
        updated["employee_band"] = self.rng.choice(EMPLOYEE_BANDS[new_segment])
        self._tag(customer_id, "crm_segment_change")
        self._crm_write(customer, now, updated)

    def _crm_delete(self, now: datetime, customer_id: str) -> None:
        customer = self.customers[customer_id]
        row = self.crm_rows.get(customer.planned_crm_account_id)
        if row is None:
            return
        updated = dict(row)
        updated["is_deleted"] = "true"
        self._tag(customer_id, "crm_deleted")
        self._crm_write(customer, now, updated)

    # -------------------------------------------------------- subscriptions

    def _create_subscription(
        self, customer: Customer, at: datetime, allow_trial: bool
    ) -> Subscription:
        rng = self.rng
        rates = self.rates
        number = self._next("subscription")
        sub_id = f"sub_{number:06d}"
        plan_code = weighted_choice(rng, PLAN_WEIGHTS)
        interval = (
            "year" if plan_code == "enterprise" or rng.random() < rates.annual_share else "month"
        )
        quantity = rng.randint(*SEAT_RANGES[plan_code])
        items = [
            self._item(
                sub_id=sub_id,
                seq=1,
                plan_code=plan_code,
                interval=interval,
                currency=customer.currency,
                quantity=quantity,
                at=at,
            )
        ]
        if (
            interval == "month"
            and plan_code in ("growth", "scale")
            and rng.random() < rates.add_on_share
        ):
            items.append(
                self._item(
                    sub_id=sub_id,
                    seq=2,
                    plan_code="premium_support",
                    interval="month",
                    currency=customer.currency,
                    quantity=1,
                    at=at,
                )
            )
            self._tag(customer.customer_id, "add_on")
        trial = allow_trial and rng.random() < rates.trial_share
        paid_start = at + timedelta(days=rates.trial_days) if trial else at
        discount = None
        if rng.random() < rates.discount_share:
            # WELCOME20 is a self-serve monthly promotion; annual plans only get PARTNER10.
            welcome = interval == "month" and rng.random() < rates.welcome20_share_of_discounts
            coupon = COUPONS["WELCOME20" if welcome else "PARTNER10"]
            end = (
                add_months(paid_start, coupon.duration_in_months)
                if coupon.duration_in_months is not None
                else None
            )
            discount = Discount(
                coupon.coupon_id,
                coupon.percent_off,
                coupon.duration,
                coupon.duration_in_months,
                paid_start,
                end,
            )
            self._tag(customer.customer_id, f"discount_{coupon.coupon_id.lower()}")
        sub = Subscription(
            subscription_id=sub_id,
            customer_id=customer.customer_id,
            status="trialing" if trial else "active",
            currency=customer.currency,
            items=items,
            discount=discount,
            trial_start=at if trial else None,
            trial_end=paid_start if trial else None,
            current_period_start=at,
            current_period_end=paid_start if trial else add_months(at, INTERVAL_MONTHS[interval]),
            cancel_at_period_end=False,
            canceled_at=None,
            ended_at=None,
            cancellation_reason=None,
            start_date=at,
            created_at=at,
            anchor=None if trial else at,
            item_seq=len(items),
        )
        self.subscriptions[sub_id] = sub
        self.customer_subscriptions[customer.customer_id].append(sub_id)
        self._tag(
            customer.customer_id, "interval_annual" if interval == "year" else "interval_monthly"
        )
        if items[0].price_id.endswith("_v2"):
            self._tag(customer.customer_id, "price_v2")
        self._emit_subscription(sub, "subscription.created", at, None)
        if trial:
            self._tag(customer.customer_id, "trial")
            self._schedule(paid_start, _Action("trial_end", sub_id))
        else:
            self._start_billing(sub, at)
        return sub

    def _start_billing(self, sub: Subscription, at: datetime) -> None:
        self._finalize_invoice(
            sub,
            at + SECOND,
            "subscription_create",
            self._period_lines(sub),
            period_start=sub.current_period_start,
            period_end=sub.current_period_end,
        )
        self._schedule(
            sub.current_period_end, _Action("renew", sub.subscription_id, sub.period_index)
        )
        self._schedule_review(sub, 0)

    def _schedule_review(self, sub: Subscription, tick: int) -> None:
        if sub.anchor is None:
            raise RuntimeError(f"{sub.subscription_id} has no billing anchor")
        offset = timedelta(seconds=self.rng.randint(86_400, 26 * 86_400))
        self._schedule(
            add_months(sub.anchor, tick) + offset, _Action("review", sub.subscription_id, tick)
        )

    def _trial_end(self, now: datetime, sub_id: str) -> None:
        sub = self.subscriptions[sub_id]
        if sub.status != "trialing":
            return
        before = sub.to_object()
        if self.rng.random() < self.rates.trial_conversion:
            sub.status = "active"
            sub.anchor = now
            sub.current_period_start = now
            sub.current_period_end = add_months(now, sub.interval_months)
            self._tag(sub.customer_id, "trial_converted")
            self._emit_subscription(sub, "subscription.updated", now, before)
            self._start_billing(sub, now)
            return
        sub.status = "canceled"
        sub.canceled_at = now
        sub.ended_at = now
        sub.cancellation_reason = "trial_expired"
        self._tag(sub.customer_id, "trial_expired")
        self._emit_subscription(sub, "subscription.canceled", now, before)
        if self.rng.random() < 0.5:
            delay = timedelta(days=self.rng.randint(30, 60), seconds=self.rng.randint(0, 86_399))
            self._schedule(now + delay, _Action("crm_delete", sub.customer_id))

    def _period_lines(self, sub: Subscription) -> list[_Line]:
        lines = []
        start = sub.current_period_start
        percent = sub.discount.percent_off if sub.discount and sub.discount.active_at(start) else 0
        for item in sub.items:
            amount = item.unit_amount * item.quantity
            plan_name = PLANS[item.plan_code].name
            lines.append(
                _Line(
                    "subscription",
                    item.price_id,
                    item.plan_code,
                    item.quantity,
                    amount,
                    round_half_up_div(amount * percent, 100),
                    start,
                    sub.current_period_end,
                    f"{item.quantity} x {plan_name} ({item.billing_interval}ly)",
                )
            )
        return lines

    def _finalize_invoice(
        self,
        sub: Subscription,
        at: datetime,
        reason: str,
        specs: list[_Line],
        *,
        period_start: datetime,
        period_end: datetime,
    ) -> None:
        number = self._next("invoice")
        invoice_id = f"in_{number:08d}"
        lines = [
            InvoiceLine(
                f"il_{number:08d}_{index}",
                spec.line_type,
                spec.price_id,
                spec.plan_code,
                spec.quantity,
                spec.amount,
                spec.discount_amount,
                spec.period_start,
                spec.period_end,
                spec.description,
            )
            for index, spec in enumerate(specs, start=1)
        ]
        inv = Invoice(
            invoice_id=invoice_id,
            customer_id=sub.customer_id,
            subscription_id=sub.subscription_id,
            currency=sub.currency,
            status="open",
            billing_reason=reason,
            invoice_date=at,
            due_date=at,
            period_start=period_start,
            period_end=period_end,
            lines=lines,
        )
        if inv.total < 0:
            raise RuntimeError(f"{invoice_id} has a negative total; credit notes are not simulated")
        self.invoices[invoice_id] = inv
        if inv.total == 0:
            self._emit_invoice(inv, "invoice.finalized", at, None)
            before = inv.to_object()
            inv.status = "paid"
            self._emit_invoice(inv, "invoice.paid", at + SECOND, before)
            return
        if sub.open_invoice_id is not None:
            raise RuntimeError(f"{sub.subscription_id} would have two open invoices")
        inv.next_payment_attempt = at + timedelta(seconds=60)
        self._emit_invoice(inv, "invoice.finalized", at, None)
        sub.open_invoice_id = invoice_id
        self._schedule(inv.next_payment_attempt, _Action("attempt", invoice_id, 1))

    def _renew(self, now: datetime, sub_id: str, period_index: int) -> None:
        sub = self.subscriptions[sub_id]
        if sub.status == "canceled" or sub.period_index != period_index:
            return
        if sub.cancel_at_period_end:
            self._end_subscription(sub, now, "customer_request")
            return
        if sub.anchor is None:
            raise RuntimeError(f"{sub_id} has no billing anchor")
        before = sub.to_object()
        if sub.pending_items is not None:
            sub.items = sub.pending_items
            sub.pending_items = None
        sub.period_index += 1
        sub.current_period_start = now
        sub.current_period_end = add_months(
            sub.anchor, (sub.period_index + 1) * sub.interval_months
        )
        sub.period_payment_id = None
        self._emit_subscription(sub, "subscription.updated", now, before)
        self._finalize_invoice(
            sub,
            now + SECOND,
            "subscription_cycle",
            self._period_lines(sub),
            period_start=sub.current_period_start,
            period_end=sub.current_period_end,
        )
        self._schedule(sub.current_period_end, _Action("renew", sub_id, sub.period_index))

    def _review(self, now: datetime, sub_id: str, tick: int) -> None:
        sub = self.subscriptions[sub_id]
        if sub.status == "canceled":
            return
        self._schedule_review(sub, tick + 1)
        if (
            sub.status != "active"
            or sub.cancel_at_period_end
            or sub.pending_items is not None
            or sub.open_invoice_id is not None
            or seconds_between(now, sub.current_period_end) <= REVIEW_BLACKOUT_SECONDS
        ):
            return
        draw = self.rng.random()
        rates = self.rates
        if draw < rates.monthly_cancel:
            self._cancel(sub, now)
        elif draw < rates.monthly_cancel + rates.monthly_upgrade:
            self._upgrade(sub, now)
        elif draw < rates.monthly_cancel + rates.monthly_upgrade + rates.monthly_downgrade:
            self._downgrade(sub, now)

    def _cancel(self, sub: Subscription, now: datetime) -> None:
        if self.rng.random() < self.rates.cancel_at_period_end_share:
            before = sub.to_object()
            sub.cancel_at_period_end = True
            sub.canceled_at = now
            sub.cancellation_reason = "customer_request"
            self._tag(sub.customer_id, "cancel_at_period_end")
            self._emit_subscription(sub, "subscription.updated", now, before)
            return
        self._tag(sub.customer_id, "cancel_immediate")
        remaining = seconds_between(now, sub.current_period_end)
        period = seconds_between(sub.current_period_start, sub.current_period_end)
        payment_id = sub.period_payment_id
        annual = sub.interval == "year"
        self._end_subscription(sub, now, "customer_request")
        if annual and payment_id is not None:
            payment = self.payments[payment_id]
            prorated = round_half_up_div(payment.amount * remaining, period)
            amount = min(prorated, payment.amount - self.refunded.get(payment_id, 0))
            if amount > 0:
                self._tag(sub.customer_id, "refund_prorated")
                self._refund(payment, amount, "subscription_canceled", now + timedelta(seconds=60))

    def _upgrade(self, sub: Subscription, now: datetime) -> None:
        base = sub.items[0]
        plan = PLANS[base.plan_code]
        max_tier = 4 if sub.interval == "year" else 3
        has_add_on = any(item.plan_code == "premium_support" for item in sub.items)
        options = ["seats"]
        if plan.tier < max_tier:
            options.append("tier")
        if sub.interval == "month" and not has_add_on and base.plan_code in ("growth", "scale"):
            options.append("add_on")
        choice = self.rng.choice(options)
        new_items = list(sub.items)
        changes: list[tuple[Item | None, Item]] = []
        if choice == "tier":
            upgraded = self._repriced(base, BASE_PLANS_BY_TIER[plan.tier + 1], sub.currency, now)
            new_items[0] = upgraded
            changes.append((base, upgraded))
        elif choice == "seats":
            upgraded = replace(
                base, quantity=base.quantity + self.rng.randint(1, max(1, base.quantity // 3))
            )
            new_items[0] = upgraded
            changes.append((base, upgraded))
        else:
            sub.item_seq += 1
            add_on = self._item(
                sub_id=sub.subscription_id,
                seq=sub.item_seq,
                plan_code="premium_support",
                interval="month",
                currency=sub.currency,
                quantity=1,
                at=now,
            )
            new_items.append(add_on)
            changes.append((None, add_on))
        before = sub.to_object()
        sub.items = new_items
        self._tag(sub.customer_id, f"upgrade_{choice}")
        if new_items[0].price_id.endswith("_v2"):
            self._tag(sub.customer_id, "price_v2")
        self._emit_subscription(sub, "subscription.updated", now, before)

        remaining = seconds_between(now, sub.current_period_end)
        period = seconds_between(sub.current_period_start, sub.current_period_end)
        day = now.date().isoformat()
        lines: list[_Line] = []
        for old, new in changes:
            for item, sign, label in ((old, -1, "Unused"), (new, 1, "Remaining")):
                if item is None:
                    continue
                full = item.unit_amount * item.quantity
                lines.append(
                    _Line(
                        "proration",
                        item.price_id,
                        item.plan_code,
                        item.quantity,
                        sign * round_half_up_div(full * remaining, period),
                        0,
                        now,
                        sub.current_period_end,
                        f"{label} time on {item.quantity} x "
                        f"{PLANS[item.plan_code].name} after {day}",
                    )
                )
        self._finalize_invoice(
            sub,
            now + SECOND,
            "subscription_update",
            lines,
            period_start=now,
            period_end=sub.current_period_end,
        )

    def _downgrade(self, sub: Subscription, now: datetime) -> None:
        base = sub.items[0]
        plan = PLANS[base.plan_code]
        has_add_on = any(item.plan_code == "premium_support" for item in sub.items)
        options = []
        if plan.tier > 1:
            options.append("tier")
        if base.quantity > 1:
            options.append("seats")
        if has_add_on:
            options.append("remove_add_on")
        if not options:
            return
        choice = self.rng.choice(options)
        new_items = list(sub.items)
        if choice == "tier":
            new_items[0] = self._repriced(
                base, BASE_PLANS_BY_TIER[plan.tier - 1], sub.currency, now
            )
        elif choice == "seats":
            decrement = self.rng.randint(1, max(1, base.quantity // 3))
            new_items[0] = replace(base, quantity=max(1, base.quantity - decrement))
        else:
            new_items = [item for item in new_items if item.plan_code != "premium_support"]
        # Downgrades are applied at current_period_end by _renew (spec section 6).
        sub.pending_items = new_items
        self._tag(sub.customer_id, f"downgrade_{choice}")

    def _end_subscription(self, sub: Subscription, at: datetime, reason: str) -> None:
        before = sub.to_object()
        sub.status = "canceled"
        if not sub.cancel_at_period_end or sub.canceled_at is None:
            sub.canceled_at = at
        sub.ended_at = at
        sub.cancellation_reason = reason
        sub.pending_items = None
        self._emit_subscription(sub, "subscription.canceled", at, before)
        if self.rng.random() < self.rates.reactivation_share:
            delay = timedelta(days=self.rng.randint(30, 180), seconds=self.rng.randint(0, 86_399))
            self._schedule(at + delay, _Action("reactivate", sub.customer_id))

    def _reactivate(self, now: datetime, customer_id: str) -> None:
        live = [
            sid
            for sid in self.customer_subscriptions[customer_id]
            if self.subscriptions[sid].status in LIVE_STATUSES
        ]
        if live:
            return
        self._tag(customer_id, "reactivated")
        self._create_subscription(self.customers[customer_id], now, False)

    # ------------------------------------------------------------- payments

    def _attempt(self, now: datetime, invoice_id: str, attempt: int) -> None:
        inv = self.invoices[invoice_id]
        if inv.status != "open" or inv.attempt_count != attempt - 1:
            return
        sub = self.subscriptions[inv.subscription_id]
        rates = self.rates
        if attempt == 1:
            inv.first_attempt_at = now
        failure_probability = rates.first_attempt_failure if attempt == 1 else rates.retry_failure
        failed = self.rng.random() < failure_probability
        payment = Payment(
            payment_id=f"py_{self._next('payment'):08d}",
            invoice_id=invoice_id,
            customer_id=inv.customer_id,
            amount=inv.amount_remaining,
            currency=inv.currency,
            status="failed" if failed else "succeeded",
            failure_code=weighted_choice(self.rng, FAILURE_CODES) if failed else None,
            attempt_number=attempt,
            attempted_at=now,
        )
        self.payments[payment.payment_id] = payment
        self._emit(
            "payment.failed" if failed else "payment.succeeded",
            payment.payment_id,
            now,
            payment.to_object(),
            region=self._region(inv.customer_id),
            customer_id=inv.customer_id,
        )
        before = inv.to_object()
        inv.attempt_count = attempt
        if not failed:
            inv.status = "paid"
            inv.amount_paid = inv.total
            inv.next_payment_attempt = None
            self._emit_invoice(inv, "invoice.paid", now + SECOND, before)
            sub.open_invoice_id = None
            if (
                inv.billing_reason != "subscription_update"
                and inv.period_start == sub.current_period_start
            ):
                sub.period_payment_id = payment.payment_id
            if sub.status == "past_due":
                sub_before = sub.to_object()
                sub.status = "active"
                self._tag(sub.customer_id, "payment_recovered")
                self._emit_subscription(sub, "subscription.updated", now + 2 * SECOND, sub_before)
            if self.rng.random() < rates.partial_refund_share:
                delay = timedelta(days=self.rng.randint(1, 20), seconds=self.rng.randint(0, 86_399))
                percent = self.rng.randint(10, 50)
                self._schedule(now + delay, _Action("partial_refund", payment.payment_id, percent))
            return

        self._tag(sub.customer_id, "payment_failed")
        if attempt < MAX_ATTEMPTS:
            if inv.first_attempt_at is None:
                raise RuntimeError(f"{invoice_id} has no first attempt")
            inv.next_payment_attempt = inv.first_attempt_at + timedelta(
                days=rates.retry_offsets_days[attempt - 1]
            )
            self._emit_invoice(inv, "invoice.payment_failed", now + SECOND, before)
            if sub.status == "active":
                sub_before = sub.to_object()
                sub.status = "past_due"
                self._emit_subscription(sub, "subscription.updated", now + 2 * SECOND, sub_before)
            if self.rng.random() < rates.dunning_voluntary_cancel:
                delay = timedelta(days=1, seconds=self.rng.randint(0, 20 * 3_600))
                self._schedule(now + delay, _Action("dunning_cancel", invoice_id, attempt))
            else:
                self._schedule(
                    inv.next_payment_attempt, _Action("attempt", invoice_id, attempt + 1)
                )
            return

        inv.next_payment_attempt = None
        self._emit_invoice(inv, "invoice.payment_failed", now + SECOND, before)
        before = inv.to_object()
        inv.status = "uncollectible"
        self._emit_invoice(inv, "invoice.marked_uncollectible", now + 2 * SECOND, before)
        sub.open_invoice_id = None
        self._tag(sub.customer_id, "involuntary_churn")
        self._end_subscription(sub, now + 3 * SECOND, "payment_failed")

    def _dunning_cancel(self, now: datetime, invoice_id: str, attempt: int) -> None:
        inv = self.invoices[invoice_id]
        if inv.status != "open" or inv.attempt_count != attempt:
            return
        sub = self.subscriptions[inv.subscription_id]
        before = inv.to_object()
        inv.status = "void"
        inv.next_payment_attempt = None
        self._emit_invoice(inv, "invoice.voided", now, before)
        sub.open_invoice_id = None
        self._tag(sub.customer_id, "dunning_voluntary_cancel")
        self._end_subscription(sub, now + SECOND, "customer_request")

    def _partial_refund(self, now: datetime, payment_id: str, percent: int) -> None:
        payment = self.payments[payment_id]
        requested = round_half_up_div(payment.amount * percent, 100)
        amount = min(requested, payment.amount - self.refunded.get(payment_id, 0))
        if amount > 0:
            self._tag(payment.customer_id, "refund_service_issue")
            self._refund(payment, amount, "service_issue", now)

    def _refund(self, payment: Payment, amount: int, reason: str, at: datetime) -> None:
        if at >= self.horizon:
            return
        refund = Refund(
            refund_id=f"re_{self._next('refund'):06d}",
            payment_id=payment.payment_id,
            invoice_id=payment.invoice_id,
            customer_id=payment.customer_id,
            amount=amount,
            currency=payment.currency,
            reason=reason,
            refunded_at=at,
        )
        self.refunds.append(refund)
        self.refunded[payment.payment_id] = self.refunded.get(payment.payment_id, 0) + amount
        self._emit(
            "refund.created",
            refund.refund_id,
            at,
            refund.to_object(),
            region=self._region(payment.customer_id),
            customer_id=payment.customer_id,
        )


def simulate(config: GeneratorConfig) -> SimulationResult:
    return Simulator(config).run()
