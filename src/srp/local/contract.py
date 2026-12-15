"""Parsing and contract validation used by the CDC step (spec section 3.2, rules 2 and 3).

The checks are the rule-3 gate table of the specification, scope by scope, so that the local
simulation and the Snowflake CDC procedure quarantine the same rows. The gate exists because
CLEAN is insert-only: any value a staging model casts or tests must be valid before it gets
there, otherwise one bad event either corrupts a metric silently or blocks every build.
Unknown extra fields are ignored (schema v2 additions). The first violation names the rule
in ERROR_DETAIL; tests/unit/local/test_contract_parity.py keeps the JSON Schemas in
`contracts/` at least as strict for every rule.
"""

from __future__ import annotations

import json
import re
from collections.abc import Callable
from datetime import datetime
from typing import Any, Final

BILLING_EVENT_TYPES: Final[dict[str, str]] = {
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
USAGE_EVENT_NAMES: Final[frozenset[str]] = frozenset(
    {"login", "dashboard_viewed", "report_created", "export_run", "api_call"}
)
CURRENCIES: Final[frozenset[str]] = frozenset({"USD", "EUR", "GBP"})
PLAN_CODES: Final[frozenset[str]] = frozenset(
    {"starter", "growth", "scale", "enterprise", "premium_support"}
)
BILLING_INTERVALS: Final[frozenset[str]] = frozenset({"month", "year"})
SUBSCRIPTION_STATUSES: Final[frozenset[str]] = frozenset(
    {"trialing", "active", "past_due", "canceled"}
)
CANCELLATION_REASONS: Final[frozenset[str]] = frozenset(
    {"customer_request", "payment_failed", "trial_expired"}
)
DISCOUNT_DURATIONS: Final[frozenset[str]] = frozenset({"forever", "repeating"})
INVOICE_STATUSES: Final[frozenset[str]] = frozenset({"open", "paid", "void", "uncollectible"})
LINE_TYPES: Final[frozenset[str]] = frozenset({"subscription", "proration"})
PAYMENT_STATUSES: Final[frozenset[str]] = frozenset({"succeeded", "failed"})

_TIMESTAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")


class InvalidJson:
    """Marker for a line that TRY_PARSE_JSON would turn into NULL."""


INVALID_JSON: Final = InvalidJson()


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate key {key!r}")
        result[key] = value
    return result


def _reject_constant(name: str) -> Any:
    raise ValueError(f"non-standard JSON constant {name}")


def _has_lone_surrogate(value: Any) -> bool:
    if isinstance(value, str):
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            return True
        return False
    if isinstance(value, dict):
        return any(_has_lone_surrogate(k) or _has_lone_surrogate(v) for k, v in value.items())
    if isinstance(value, list):
        return any(_has_lone_surrogate(v) for v in value)
    return False


def try_parse_json(line: str) -> Any:
    """Return the parsed value, or INVALID_JSON where Snowflake TRY_PARSE_JSON returns NULL.

    Stricter than Python's default parser on purpose: duplicate keys, NaN/Infinity and lone
    UTF-16 surrogates are rejected, as Snowflake (duplicate keys) and DuckDB's JSON type
    (surrogates) would.
    """
    try:
        value = json.loads(
            line, object_pairs_hook=_reject_duplicate_keys, parse_constant=_reject_constant
        )
    except ValueError:
        return INVALID_JSON
    if "\\u" in line and _has_lone_surrogate(value):
        return INVALID_JSON
    return value


def is_iso_timestamp(value: Any) -> bool:
    if not isinstance(value, str) or not _TIMESTAMP_RE.match(value):
        return False
    try:
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return False
    return True


def _is_int(value: Any) -> bool:
    # JSON integer literal only: 4900.0 parses to float and is rejected on purpose.
    return isinstance(value, int) and not isinstance(value, bool)


class _Checker:
    """Collects violations; each method checks one rule of the gate table for one field.

    Methods return the value when it passed, so cross-field rules only run on valid input.
    ISO-8601 timestamps of this contract compare correctly as strings.
    """

    def __init__(self) -> None:
        self.violations: list[str] = []

    def add(self, message: str) -> None:
        self.violations.append(message)

    def present(self, obj: dict[str, Any], key: str, path: str) -> bool:
        if key not in obj or obj[key] is None:
            self.add(f"missing field: {path}{key}")
            return False
        return True

    def string(self, obj: dict[str, Any], key: str, path: str = "") -> str | None:
        if not self.present(obj, key, path):
            return None
        value = obj[key]
        if not isinstance(value, str) or not value:
            self.add(f"invalid type: {path}{key} must be a non-empty string")
            return None
        return value

    def enum(
        self, obj: dict[str, Any], key: str, allowed: frozenset[str], path: str = ""
    ) -> str | None:
        if not self.present(obj, key, path):
            return None
        value = obj[key]
        if not isinstance(value, str) or value not in allowed:
            self.add(f"invalid value: {path}{key} = {value!r}")
            return None
        return value

    def nullable_enum(
        self, obj: dict[str, Any], key: str, allowed: frozenset[str], path: str = ""
    ) -> None:
        value = obj.get(key)
        if value is not None and (not isinstance(value, str) or value not in allowed):
            self.add(f"invalid value: {path}{key} = {value!r}")

    def integer(
        self,
        obj: dict[str, Any],
        key: str,
        path: str = "",
        *,
        minimum: int | None = None,
        maximum: int | None = None,
    ) -> int | None:
        if not self.present(obj, key, path):
            return None
        value = obj[key]
        if not _is_int(value):
            self.add(f"non-integer value: {path}{key}")
            return None
        if (minimum is not None and value < minimum) or (maximum is not None and value > maximum):
            self.add(f"out of range: {path}{key} = {value}")
            return None
        return int(value)

    def boolean(self, obj: dict[str, Any], key: str, path: str = "") -> None:
        if self.present(obj, key, path) and not isinstance(obj[key], bool):
            self.add(f"invalid type: {path}{key} must be a boolean")

    def timestamp(self, obj: dict[str, Any], key: str, path: str = "") -> str | None:
        if not self.present(obj, key, path):
            return None
        value = obj[key]
        if not is_iso_timestamp(value):
            self.add(f"invalid timestamp: {path}{key}")
            return None
        return str(value)

    def nullable_timestamp(self, obj: dict[str, Any], key: str, path: str = "") -> str | None:
        value = obj.get(key)
        if value is None:
            return None
        if not is_iso_timestamp(value):
            self.add(f"invalid timestamp: {path}{key}")
            return None
        return str(value)

    def objects(
        self, obj: dict[str, Any], key: str, path: str, *, non_empty: bool = False
    ) -> list[dict[str, Any]]:
        value = obj.get(key)
        if not isinstance(value, list) or not all(isinstance(v, dict) for v in value):
            self.add(f"missing field: {path}{key} must be an array of objects")
            return []
        if non_empty and not value:
            self.add(f"invalid value: {path}{key} must not be empty")
        return value


def validate_billing_event(envelope: Any) -> list[str]:
    """Contract violations of a parsed billing envelope (empty list = valid)."""
    if not isinstance(envelope, dict):
        return ["envelope is not a JSON object"]
    check = _Checker()
    check.string(envelope, "event_id")
    check.string(envelope, "entity_id")
    event_type = check.enum(envelope, "event_type", frozenset(BILLING_EVENT_TYPES))
    entity_type = BILLING_EVENT_TYPES.get(event_type or "")
    if entity_type is not None and envelope.get("entity_type") != entity_type:
        check.add(f"invalid value: entity_type must be {entity_type} for {event_type}")
    check.timestamp(envelope, "occurred_at")
    check.timestamp(envelope, "emitted_at")
    check.integer(envelope, "entity_version", minimum=1)
    check.integer(envelope, "schema_version", minimum=1, maximum=2)
    if "supersedes_event_id" not in envelope:
        check.add("missing field: supersedes_event_id")
    elif envelope["supersedes_event_id"] is not None and not isinstance(
        envelope["supersedes_event_id"], str
    ):
        check.add("invalid type: supersedes_event_id must be a string or null")
    data = envelope.get("data")
    obj = data.get("object") if isinstance(data, dict) else None
    if not isinstance(obj, dict):
        check.add("missing field: data.object")
        return check.violations
    if entity_type is not None:
        _ENTITY_RULES[entity_type](check, obj, "data.object.")
    return check.violations


def _price(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "price_id", path)
    check.enum(obj, "plan_code", PLAN_CODES, path)
    check.enum(obj, "billing_interval", BILLING_INTERVALS, path)
    check.enum(obj, "currency", CURRENCIES, path)
    check.integer(obj, "unit_amount", path, minimum=0)
    check.boolean(obj, "active", path)
    # Parsed by stg_billing__prices; a bad value would fail the cast for every build.
    check.integer(obj, "plan_tier", path)
    check.timestamp(obj, "created_at", path)


def _customer(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "customer_id", path)
    check.enum(obj, "currency", CURRENCIES, path)
    check.timestamp(obj, "created_at", path)


def _subscription(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "subscription_id", path)
    check.string(obj, "customer_id", path)
    check.enum(obj, "status", SUBSCRIPTION_STATUSES, path)
    check.enum(obj, "currency", CURRENCIES, path)
    intervals: set[str] = set()
    for i, item in enumerate(check.objects(obj, "items", path, non_empty=True)):
        item_path = f"{path}items[{i}]."
        check.string(item, "price_id", item_path)
        interval = check.enum(item, "billing_interval", BILLING_INTERVALS, item_path)
        if interval is not None:
            intervals.add(interval)
        check.integer(item, "unit_amount", item_path, minimum=0)
        check.integer(item, "quantity", item_path, minimum=1)
    if len(intervals) > 1:
        check.add(f"invalid value: {path}items billing_interval differs between items")
    discount = obj.get("discount")
    if discount is not None:
        _discount(check, discount, f"{path}discount.")
    check.nullable_enum(obj, "cancellation_reason", CANCELLATION_REASONS, path)
    period_start = check.timestamp(obj, "current_period_start", path)
    period_end = check.timestamp(obj, "current_period_end", path)
    if period_start is not None and period_end is not None and period_start >= period_end:
        check.add(f"invalid value: {path}current_period_start must be < current_period_end")
    # Parsed by stg_billing__subscription_events.
    for key in ("trial_start", "trial_end", "canceled_at", "ended_at"):
        check.nullable_timestamp(obj, key, path)
    check.timestamp(obj, "start_date", path)
    check.timestamp(obj, "created_at", path)
    check.boolean(obj, "cancel_at_period_end", path)


def _discount(check: _Checker, discount: Any, path: str) -> None:
    if not isinstance(discount, dict):
        check.add(f"invalid type: {path.rstrip('.')} must be an object or null")
        return
    check.integer(discount, "percent_off", path, minimum=1, maximum=100)
    check.enum(discount, "duration", DISCOUNT_DURATIONS, path)
    start = check.timestamp(discount, "start", path)
    end = check.nullable_timestamp(discount, "end", path)
    if start is not None and end is not None and end <= start:
        check.add(f"invalid value: {path}end must be > start")
    months = discount.get("duration_in_months")
    if months is not None and not _is_int(months):
        check.add(f"non-integer value: {path}duration_in_months")


def _invoice(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "invoice_id", path)
    check.string(obj, "customer_id", path)
    check.enum(obj, "currency", CURRENCIES, path)
    check.enum(obj, "status", INVOICE_STATUSES, path)
    for i, line in enumerate(check.objects(obj, "lines", path)):
        line_path = f"{path}lines[{i}]."
        check.integer(line, "amount", line_path)
        check.integer(line, "discount_amount", line_path, minimum=0)
        start = check.timestamp(line, "period_start", line_path)
        end = check.timestamp(line, "period_end", line_path)
        if start is not None and end is not None and start > end:
            check.add(f"invalid value: {line_path}period_start must be <= period_end")
        # Parsed and tested by stg_billing__invoice_lines.
        check.string(line, "line_id", line_path)
        check.enum(line, "line_type", LINE_TYPES, line_path)
        check.integer(line, "quantity", line_path, minimum=1)
    check.integer(obj, "total", path)
    check.integer(obj, "amount_paid", path, minimum=0)
    # Parsed by stg_billing__invoices.
    for key in ("subtotal", "discount_total", "amount_remaining", "attempt_count"):
        check.integer(obj, key, path)
    for key in ("invoice_date", "due_date", "period_start", "period_end"):
        check.timestamp(obj, key, path)
    check.nullable_timestamp(obj, "next_payment_attempt", path)


def _payment(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "payment_id", path)
    check.string(obj, "invoice_id", path)
    check.integer(obj, "amount", path, minimum=1)
    check.enum(obj, "currency", CURRENCIES, path)
    check.enum(obj, "status", PAYMENT_STATUSES, path)
    check.integer(obj, "attempt_number", path, minimum=1, maximum=4)
    check.timestamp(obj, "attempted_at", path)


def _refund(check: _Checker, obj: dict[str, Any], path: str) -> None:
    check.string(obj, "refund_id", path)
    check.string(obj, "payment_id", path)
    check.integer(obj, "amount", path, minimum=1)
    check.enum(obj, "currency", CURRENCIES, path)
    check.timestamp(obj, "refunded_at", path)


_ENTITY_RULES: Final[dict[str, Callable[[_Checker, dict[str, Any], str], None]]] = {
    "price": _price,
    "customer": _customer,
    "subscription": _subscription,
    "invoice": _invoice,
    "payment": _payment,
    "refund": _refund,
}


def validate_usage_event(event: Any) -> list[str]:
    """Contract violations of a parsed product usage event (empty list = valid)."""
    if not isinstance(event, dict):
        return ["event is not a JSON object"]
    check = _Checker()
    check.string(event, "event_id")
    check.string(event, "customer_id")
    check.enum(event, "event_name", USAGE_EVENT_NAMES)
    check.timestamp(event, "occurred_at")
    # NOT NULL in CLEAN and cast there; a bad value would fail the whole CDC batch.
    check.string(event, "user_id")
    check.timestamp(event, "received_at")
    properties = event.get("properties")
    if isinstance(properties, dict) and properties.get("duration_ms") is not None:
        check.integer(properties, "duration_ms", "properties.", minimum=0)
    return check.violations
