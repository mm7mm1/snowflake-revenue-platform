"""Mutable simulation entities and the immutable records the truth is computed from."""

from __future__ import annotations

import copy
import json
from dataclasses import dataclass, field, replace
from datetime import UTC, date, datetime
from typing import Any

from srp.generator.catalog import INTERVAL_MONTHS
from srp.generator.timeutil import iso, iso_or_none

JsonDict = dict[str, Any]

ENTITY_OF_EVENT_TYPE: dict[str, str] = {
    "price.created": "price",
    "price.updated": "price",
    "customer.created": "customer",
    "customer.updated": "customer",
    "subscription.created": "subscription",
    "subscription.updated": "subscription",
    "subscription.canceled": "subscription",
    "invoice.finalized": "invoice",
    "invoice.paid": "invoice",
    "invoice.payment_failed": "invoice",
    "invoice.voided": "invoice",
    "invoice.marked_uncollectible": "invoice",
    "payment.succeeded": "payment",
    "payment.failed": "payment",
    "refund.created": "refund",
}


@dataclass
class Price:
    price_id: str
    product_id: str
    plan_code: str
    plan_name: str
    plan_tier: int
    billing_interval: str
    currency: str
    unit_amount: int
    active: bool
    created_at: datetime
    version: int

    def to_object(self) -> JsonDict:
        return {
            "price_id": self.price_id,
            "product_id": self.product_id,
            "plan_code": self.plan_code,
            "plan_name": self.plan_name,
            "plan_tier": self.plan_tier,
            "billing_interval": self.billing_interval,
            "currency": self.currency,
            "unit_amount": self.unit_amount,
            "active": self.active,
            "created_at": iso(self.created_at),
        }


@dataclass
class Customer:
    customer_id: str
    crm_account_id: str | None
    email: str
    name: str
    currency: str
    country_code: str
    region: str
    created_at: datetime
    planned_crm_account_id: str

    def to_object(self) -> JsonDict:
        return {
            "customer_id": self.customer_id,
            "crm_account_id": self.crm_account_id,
            "email": self.email,
            "name": self.name,
            "currency": self.currency,
            "country_code": self.country_code,
            "created_at": iso(self.created_at),
        }

    @property
    def source_region(self) -> str:
        return "eu-west" if self.region == "EMEA" else "us-east"


@dataclass(frozen=True)
class Item:
    item_id: str
    price_id: str
    plan_code: str
    billing_interval: str
    unit_amount: int
    quantity: int

    def to_object(self) -> JsonDict:
        return {
            "item_id": self.item_id,
            "price_id": self.price_id,
            "plan_code": self.plan_code,
            "billing_interval": self.billing_interval,
            "unit_amount": self.unit_amount,
            "quantity": self.quantity,
        }


@dataclass(frozen=True)
class Discount:
    coupon_id: str
    percent_off: int
    duration: str
    duration_in_months: int | None
    start: datetime
    end: datetime | None

    def active_at(self, ts: datetime) -> bool:
        """Half-open [start, end) membership used for invoicing."""
        return self.start <= ts and (self.end is None or ts < self.end)

    def to_object(self) -> JsonDict:
        return {
            "coupon_id": self.coupon_id,
            "percent_off": self.percent_off,
            "duration": self.duration,
            "duration_in_months": self.duration_in_months,
            "start": iso(self.start),
            "end": iso_or_none(self.end),
        }


@dataclass
class Subscription:
    subscription_id: str
    customer_id: str
    status: str
    currency: str
    items: list[Item]
    discount: Discount | None
    trial_start: datetime | None
    trial_end: datetime | None
    current_period_start: datetime
    current_period_end: datetime
    cancel_at_period_end: bool
    canceled_at: datetime | None
    ended_at: datetime | None
    cancellation_reason: str | None
    start_date: datetime
    created_at: datetime
    # Simulation-only state, never serialized.
    anchor: datetime | None = None
    period_index: int = 0
    item_seq: int = 0
    pending_items: list[Item] | None = None
    open_invoice_id: str | None = None
    period_payment_id: str | None = None

    @property
    def interval(self) -> str:
        return self.items[0].billing_interval

    @property
    def interval_months(self) -> int:
        return INTERVAL_MONTHS[self.interval]

    def to_object(self) -> JsonDict:
        return {
            "subscription_id": self.subscription_id,
            "customer_id": self.customer_id,
            "status": self.status,
            "currency": self.currency,
            "items": [item.to_object() for item in self.items],
            "discount": None if self.discount is None else self.discount.to_object(),
            "trial_start": iso_or_none(self.trial_start),
            "trial_end": iso_or_none(self.trial_end),
            "current_period_start": iso(self.current_period_start),
            "current_period_end": iso(self.current_period_end),
            "cancel_at_period_end": self.cancel_at_period_end,
            "canceled_at": iso_or_none(self.canceled_at),
            "ended_at": iso_or_none(self.ended_at),
            "cancellation_reason": self.cancellation_reason,
            "start_date": iso(self.start_date),
            "created_at": iso(self.created_at),
        }

    def v2_extras(self) -> JsonDict:
        enterprise = any(item.plan_code == "enterprise" for item in self.items)
        return {"collection_method": "send_invoice" if enterprise else "charge_automatically"}


@dataclass(frozen=True)
class InvoiceLine:
    line_id: str
    line_type: str
    price_id: str
    plan_code: str
    quantity: int
    amount: int
    discount_amount: int
    period_start: datetime
    period_end: datetime
    description: str

    def to_object(self) -> JsonDict:
        return {
            "line_id": self.line_id,
            "line_type": self.line_type,
            "price_id": self.price_id,
            "plan_code": self.plan_code,
            "quantity": self.quantity,
            "amount": self.amount,
            "discount_amount": self.discount_amount,
            "period_start": iso(self.period_start),
            "period_end": iso(self.period_end),
            "description": self.description,
        }


@dataclass
class Invoice:
    invoice_id: str
    customer_id: str
    subscription_id: str
    currency: str
    status: str
    billing_reason: str
    invoice_date: datetime
    due_date: datetime
    period_start: datetime
    period_end: datetime
    lines: list[InvoiceLine]
    amount_paid: int = 0
    attempt_count: int = 0
    next_payment_attempt: datetime | None = None
    first_attempt_at: datetime | None = None

    @property
    def subtotal(self) -> int:
        return sum(line.amount for line in self.lines)

    @property
    def discount_total(self) -> int:
        return sum(line.discount_amount for line in self.lines)

    @property
    def total(self) -> int:
        return self.subtotal - self.discount_total

    @property
    def amount_remaining(self) -> int:
        return self.total - self.amount_paid

    def to_object(self) -> JsonDict:
        return {
            "invoice_id": self.invoice_id,
            "customer_id": self.customer_id,
            "subscription_id": self.subscription_id,
            "currency": self.currency,
            "status": self.status,
            "billing_reason": self.billing_reason,
            "invoice_date": iso(self.invoice_date),
            "due_date": iso(self.due_date),
            "period_start": iso(self.period_start),
            "period_end": iso(self.period_end),
            "lines": [line.to_object() for line in self.lines],
            "subtotal": self.subtotal,
            "discount_total": self.discount_total,
            "total": self.total,
            "amount_paid": self.amount_paid,
            "amount_remaining": self.amount_remaining,
            "attempt_count": self.attempt_count,
            "next_payment_attempt": iso_or_none(self.next_payment_attempt),
        }


@dataclass(frozen=True)
class Payment:
    payment_id: str
    invoice_id: str
    customer_id: str
    amount: int
    currency: str
    status: str
    failure_code: str | None
    attempt_number: int
    attempted_at: datetime

    def to_object(self) -> JsonDict:
        return {
            "payment_id": self.payment_id,
            "invoice_id": self.invoice_id,
            "customer_id": self.customer_id,
            "amount": self.amount,
            "currency": self.currency,
            "status": self.status,
            "failure_code": self.failure_code,
            "attempt_number": self.attempt_number,
            "attempted_at": iso(self.attempted_at),
        }


@dataclass(frozen=True)
class Refund:
    refund_id: str
    payment_id: str
    invoice_id: str
    customer_id: str
    amount: int
    currency: str
    reason: str
    refunded_at: datetime

    def to_object(self) -> JsonDict:
        return {
            "refund_id": self.refund_id,
            "payment_id": self.payment_id,
            "invoice_id": self.invoice_id,
            "customer_id": self.customer_id,
            "amount": self.amount,
            "currency": self.currency,
            "reason": self.reason,
            "refunded_at": iso(self.refunded_at),
        }


@dataclass(frozen=True)
class MrrItem:
    unit_amount: int
    quantity: int
    interval_months: int


@dataclass(frozen=True)
class SubscriptionState:
    """The MRR-relevant state recorded by the simulation for every subscription event."""

    occurred_at: datetime
    entity_version: int
    customer_id: str
    status: str
    currency: str
    items: tuple[MrrItem, ...]
    percent_off: int
    discount_start: datetime | None
    discount_end: datetime | None


@dataclass(frozen=True)
class CrmVersion:
    modified_at: datetime
    row: dict[str, str]


@dataclass
class BillingEvent:
    """One business event. `obj` is the schema-version-1 snapshot; v2 fields are added on output."""

    event_id: str
    event_type: str
    occurred_at: datetime
    emitted_at: datetime
    entity_id: str
    entity_version: int
    obj: JsonDict
    previous_attributes: JsonDict | None
    v2_object_extras: JsonDict
    source_region: str
    supersedes_event_id: str | None = None
    schema_change_at: datetime = field(default=datetime(2025, 3, 1, tzinfo=UTC))
    customer_id: str | None = None

    @property
    def entity_type(self) -> str:
        return ENTITY_OF_EVENT_TYPE[self.event_type]

    @property
    def schema_version(self) -> int:
        return 2 if self.emitted_at >= self.schema_change_at else 1

    def to_envelope(self) -> JsonDict:
        version = self.schema_version
        obj = dict(self.obj)
        if version == 2:
            obj.update(self.v2_object_extras)
        data: JsonDict = {"object": obj}
        if self.previous_attributes:
            data["previous_attributes"] = self.previous_attributes
        envelope: JsonDict = {
            "event_id": self.event_id,
            "event_type": self.event_type,
            "schema_version": version,
            "occurred_at": iso(self.occurred_at),
            "emitted_at": iso(self.emitted_at),
            "entity_type": self.entity_type,
            "entity_id": self.entity_id,
            "entity_version": self.entity_version,
            "supersedes_event_id": self.supersedes_event_id,
        }
        if version == 2:
            envelope["source_region"] = self.source_region
        envelope["data"] = data
        return envelope

    def to_json(self) -> str:
        return dumps(self.to_envelope())

    def clone(self, **changes: Any) -> BillingEvent:
        cloned = replace(self, **changes)
        if "obj" not in changes:
            cloned.obj = copy.deepcopy(self.obj)
        return cloned


@dataclass(frozen=True)
class UsageEvent:
    event_id: str
    event_name: str
    occurred_at: datetime
    received_at: datetime
    customer_id: str
    user_id: str
    properties: JsonDict

    def to_json(self) -> str:
        return dumps(
            {
                "event_id": self.event_id,
                "event_name": self.event_name,
                "occurred_at": iso(self.occurred_at),
                "received_at": iso(self.received_at),
                "customer_id": self.customer_id,
                "user_id": self.user_id,
                "properties": self.properties,
            }
        )


def dumps(value: Any) -> str:
    # Compact separators and insertion-ordered keys keep output byte-stable across runs.
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def diff_attributes(before: JsonDict, after: JsonDict) -> JsonDict:
    """Previous values of the top-level fields that changed (data.previous_attributes)."""
    return {key: before.get(key) for key in after if before.get(key) != after[key]}


def utc_date(ts: datetime) -> date:
    return ts.astimezone(UTC).date()
