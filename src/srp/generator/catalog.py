"""Plans, list prices and coupons of the fictional company (spec section 1)."""

from __future__ import annotations

from dataclasses import dataclass
from types import MappingProxyType
from typing import Final

INTERVAL_MONTHS: Final = MappingProxyType({"month": 1, "year": 12})


@dataclass(frozen=True)
class Plan:
    code: str
    name: str
    tier: int
    intervals: tuple[str, ...]
    is_add_on: bool = False


PLANS: Final = MappingProxyType(
    {
        "starter": Plan("starter", "Starter", 1, ("month", "year")),
        "growth": Plan("growth", "Growth", 2, ("month", "year")),
        "scale": Plan("scale", "Scale", 3, ("month", "year")),
        "enterprise": Plan("enterprise", "Enterprise", 4, ("year",)),
        "premium_support": Plan("premium_support", "Premium Support", 0, ("month",), True),
    }
)

BASE_PLANS_BY_TIER: Final = MappingProxyType(
    {1: "starter", 2: "growth", 3: "scale", 4: "enterprise"}
)

# Monthly list price per seat in minor units, per currency and price version. Prices are set
# per currency, never FX-converted. Annual list price = 10 x monthly.
MONTHLY_LIST_PRICES: Final = MappingProxyType(
    {
        ("starter", 1): {"USD": 1900, "EUR": 1900, "GBP": 1500},
        ("growth", 1): {"USD": 4900, "EUR": 4900, "GBP": 3900},
        ("growth", 2): {"USD": 5900, "EUR": 5900, "GBP": 4700},
        ("scale", 1): {"USD": 9900, "EUR": 9900, "GBP": 7900},
        ("enterprise", 1): {"USD": 19900, "EUR": 19900, "GBP": 15900},
        ("premium_support", 1): {"USD": 29900, "EUR": 29900, "GBP": 24900},
    }
)

SEAT_RANGES: Final = MappingProxyType(
    {"starter": (1, 10), "growth": (3, 25), "scale": (10, 80), "enterprise": (20, 120)}
)
PLAN_WEIGHTS: Final = (("starter", 40), ("growth", 35), ("scale", 18), ("enterprise", 7))


@dataclass(frozen=True)
class Coupon:
    coupon_id: str
    percent_off: int
    duration: str
    duration_in_months: int | None


COUPONS: Final = MappingProxyType(
    {
        "WELCOME20": Coupon("WELCOME20", 20, "repeating", 3),
        "PARTNER10": Coupon("PARTNER10", 10, "forever", None),
    }
)


def price_id(plan_code: str, interval: str, currency: str, version: int) -> str:
    return f"price_{plan_code}_{interval}_{currency.lower()}_v{version}"


def unit_amount(plan_code: str, interval: str, currency: str, version: int) -> int:
    monthly = MONTHLY_LIST_PRICES[(plan_code, version)][currency]
    return monthly * 10 if interval == "year" else monthly
