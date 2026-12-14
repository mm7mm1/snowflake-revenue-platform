"""Generator configuration: profiles, business rates (spec section 6) and anomaly rates (2.5)."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date
from decimal import Decimal
from types import MappingProxyType
from typing import Final

CURRENCIES: Final = ("USD", "EUR", "GBP")

# Constant-currency MRR rates (spec sections 4 and 5). dbt/seeds/fx_planning_rates.csv must
# hold the same values; tests/unit/generator/test_generator_rates.py enforces it.
PLANNING_RATES_TO_USD: Final = MappingProxyType(
    {
        "USD": Decimal("1.000000"),
        "EUR": Decimal("1.080000"),
        "GBP": Decimal("1.270000"),
    }
)


@dataclass(frozen=True)
class Profile:
    name: str
    customers: int
    # Usage events are generated only for the trailing `usage_days` of the window so that the
    # number of hourly files stays practical for local runs (docs/synthetic-data.md).
    usage_days: int


PROFILES: Final = MappingProxyType(
    {
        "tiny": Profile("tiny", 25, 14),
        "small": Profile("small", 300, 60),
        "medium": Profile("medium", 3_000, 90),
        "large": Profile("large", 30_000, 90),
    }
)


@dataclass(frozen=True)
class BusinessRates:
    """Probabilities of the business simulation (spec section 6)."""

    trial_share: float = 0.40
    trial_days: int = 14
    trial_conversion: float = 0.60
    annual_share: float = 0.30
    discount_share: float = 0.20
    welcome20_share_of_discounts: float = 0.60
    add_on_share: float = 0.15
    first_attempt_failure: float = 0.08
    retry_failure: float = 0.50
    retry_offsets_days: tuple[int, int, int] = (3, 5, 7)
    dunning_voluntary_cancel: float = 0.05
    partial_refund_share: float = 0.02
    reactivation_share: float = 0.25
    segment_change_share: float = 0.10
    late_crm_share: float = 0.30
    monthly_cancel: float = 0.020
    monthly_upgrade: float = 0.030
    monthly_downgrade: float = 0.015
    cancel_at_period_end_share: float = 0.80


@dataclass(frozen=True)
class AnomalyRates:
    """Delivery anomaly rates (spec section 2.5). Counts are max(1, round(rate * population))."""

    duplicate_event: float = 0.015
    delayed_event: float = 0.010
    invalid_json: float = 0.002
    contract_violation: float = 0.002
    correction: float = 0.010
    correction_chain_share: float = 0.20
    shuffled_file: float = 0.25
    late_file: float = 0.02
    duplicate_file: float = 0.01
    renamed_redelivery: float = 0.005
    usage_duplicate_event: float = 0.015
    usage_invalid_json: float = 0.001
    usage_contract_violation: float = 0.0005
    usage_late_file: float = 0.01
    usage_duplicate_file: float = 0.005
    fx_restatement: float = 0.02


@dataclass(frozen=True)
class GeneratorConfig:
    profile: Profile
    seed: int = 42
    start: date = date(2024, 1, 1)
    end: date = date(2025, 12, 31)
    schema_change_date: date = date(2025, 3, 1)
    growth_price_change_date: date = date(2025, 7, 1)
    business: BusinessRates = field(default_factory=BusinessRates)
    # None produces anomaly-free deliveries (schema evolution and weekend FX gaps remain,
    # because they are properties of the sources, not delivery faults).
    anomalies: AnomalyRates | None = field(default_factory=AnomalyRates)

    def __post_init__(self) -> None:
        if self.end < self.start:
            raise ValueError("end must not be before start")


def profile_by_name(name: str) -> Profile:
    try:
        return PROFILES[name]
    except KeyError:
        raise ValueError(f"unknown profile {name!r}; expected one of {sorted(PROFILES)}") from None
