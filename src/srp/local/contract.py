"""Parsing and contract validation used by the CDC step (spec section 3.2, rules 2 and 3).

The checks are exactly the rule-3 list so that the local simulation and the Snowflake CDC
procedure quarantine the same rows: required envelope fields present (with their JSON
types), known event type, ISO timestamps parse, currency in USD/EUR/GBP, quantities > 0,
amounts are integers, refund amount > 0. Unknown extra fields are ignored (schema v2).
"""

from __future__ import annotations

import json
import re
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

_TIMESTAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
_INVOICE_AMOUNTS = ("subtotal", "discount_total", "total", "amount_paid", "amount_remaining")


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
    def __init__(self) -> None:
        self.violations: list[str] = []

    def add(self, message: str) -> None:
        self.violations.append(message)

    def string(self, obj: dict[str, Any], key: str, prefix: str = "") -> str | None:
        if key not in obj or obj[key] is None:
            self.add(f"missing field: {prefix}{key}")
            return None
        value = obj[key]
        if not isinstance(value, str) or not value:
            self.add(f"invalid type: {prefix}{key} must be a non-empty string")
            return None
        return value

    def integer(self, obj: dict[str, Any], key: str, prefix: str = "") -> int | None:
        if key not in obj or obj[key] is None:
            self.add(f"missing field: {prefix}{key}")
            return None
        value = obj[key]
        if not _is_int(value):
            self.add(f"non-integer amount: {prefix}{key}")
            return None
        return int(value)

    def timestamp(self, obj: dict[str, Any], key: str) -> None:
        if key not in obj or obj[key] is None:
            self.add(f"missing field: {key}")
        elif not is_iso_timestamp(obj[key]):
            self.add(f"invalid timestamp: {key}")

    def positive_quantity(self, obj: dict[str, Any], key: str, prefix: str) -> None:
        value = obj.get(key)
        if not isinstance(value, int) or isinstance(value, bool) or value <= 0:
            self.add(f"non-positive quantity: {prefix}{key}")

    def records(self, obj: dict[str, Any], key: str, prefix: str) -> list[dict[str, Any]]:
        value = obj.get(key)
        if not isinstance(value, list) or not all(isinstance(v, dict) for v in value):
            self.add(f"missing field: {prefix}{key} must be an array of objects")
            return []
        return value


def validate_billing_event(envelope: Any) -> list[str]:
    """Contract violations of a parsed billing envelope (empty list = valid)."""
    if not isinstance(envelope, dict):
        return ["envelope is not a JSON object"]
    check = _Checker()
    for key in ("event_id", "event_type", "entity_type", "entity_id"):
        check.string(envelope, key)
    for key in ("schema_version", "entity_version"):
        if key not in envelope or envelope[key] is None:
            check.add(f"missing field: {key}")
        elif not _is_int(envelope[key]):
            check.add(f"invalid type: {key} must be an integer")
    if "supersedes_event_id" not in envelope:
        check.add("missing field: supersedes_event_id")
    elif envelope["supersedes_event_id"] is not None and not isinstance(
        envelope["supersedes_event_id"], str
    ):
        check.add("invalid type: supersedes_event_id must be a string or null")
    check.timestamp(envelope, "occurred_at")
    check.timestamp(envelope, "emitted_at")

    event_type = envelope.get("event_type")
    if isinstance(event_type, str) and event_type and event_type not in BILLING_EVENT_TYPES:
        check.add(f"unknown event_type: {event_type}")

    data = envelope.get("data")
    obj = data.get("object") if isinstance(data, dict) else None
    if not isinstance(obj, dict):
        check.add("missing field: data.object")
        return check.violations

    currency = obj.get("currency")
    if currency is None:
        check.add("missing field: data.object.currency")
    elif currency not in CURRENCIES:
        check.add(f"unknown currency: {currency}")

    entity_type = BILLING_EVENT_TYPES.get(str(event_type), envelope.get("entity_type"))
    prefix = "data.object."
    if entity_type == "price":
        check.integer(obj, "unit_amount", prefix)
    elif entity_type == "subscription":
        for i, item in enumerate(check.records(obj, "items", prefix)):
            item_prefix = f"{prefix}items[{i}]."
            check.positive_quantity(item, "quantity", item_prefix)
            check.integer(item, "unit_amount", item_prefix)
    elif entity_type == "invoice":
        for key in _INVOICE_AMOUNTS:
            check.integer(obj, key, prefix)
        for i, line in enumerate(check.records(obj, "lines", prefix)):
            line_prefix = f"{prefix}lines[{i}]."
            check.positive_quantity(line, "quantity", line_prefix)
            check.integer(line, "amount", line_prefix)
            check.integer(line, "discount_amount", line_prefix)
    elif entity_type == "payment":
        check.integer(obj, "amount", prefix)
    elif entity_type == "refund":
        amount = check.integer(obj, "amount", prefix)
        if amount is not None and amount <= 0:
            check.add("non-positive refund amount: data.object.amount")
    return check.violations


def validate_usage_event(event: Any) -> list[str]:
    """Contract violations of a parsed product usage event (empty list = valid)."""
    if not isinstance(event, dict):
        return ["event is not a JSON object"]
    check = _Checker()
    for key in ("event_id", "event_name", "customer_id", "user_id"):
        check.string(event, key)
    check.timestamp(event, "occurred_at")
    check.timestamp(event, "received_at")
    name = event.get("event_name")
    if isinstance(name, str) and name and name not in USAGE_EVENT_NAMES:
        check.add(f"unknown event_name: {name}")
    return check.violations
