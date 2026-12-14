"""Exact money arithmetic for MRR (docs/specification.md section 5.1).

Amounts are integer minor units. MRR uses decimal.Decimal with half-away-from-zero rounding
(ROUND_HALF_UP in Python's decimal module rounds ties away from zero for both signs).
"""

from __future__ import annotations

from decimal import ROUND_HALF_UP, Context, Decimal, localcontext

from srp.generator.config import PLANNING_RATES_TO_USD

MRR_QUANTUM = Decimal("0.000001")
CASH_QUANTUM = Decimal("0.00000001")
_EXACT = Context(prec=60, rounding=ROUND_HALF_UP)


def round_half_up_div(numerator: int, denominator: int) -> int:
    """Integer division rounded half away from zero, without floating point."""
    if denominator <= 0:
        raise ValueError("denominator must be positive")
    magnitude = (2 * abs(numerator) + denominator) // (2 * denominator)
    return magnitude if numerator >= 0 else -magnitude


def quantize_mrr(value: Decimal) -> Decimal:
    with localcontext(_EXACT):
        return value.quantize(MRR_QUANTUM, rounding=ROUND_HALF_UP)


def item_mrr_local(
    unit_amount: int, quantity: int, percent_off: int, interval_months: int
) -> Decimal:
    """round(unit_amount * quantity * (100 - pct) / 100 / interval_months / 100, 6).

    The numerator is an integer, so the value is computed as an exact integer division at
    micro-unit scale: amount * 10^6 / (100 * interval_months * 100).
    """
    numerator = unit_amount * quantity * (100 - percent_off) * 1_000_000
    micro_units = round_half_up_div(numerator, 100 * interval_months * 100)
    return Decimal(micro_units).scaleb(-6)


def item_mrr_usd(
    unit_amount: int, quantity: int, percent_off: int, interval_months: int, currency: str
) -> Decimal:
    local = item_mrr_local(unit_amount, quantity, percent_off, interval_months)
    with localcontext(_EXACT):
        return quantize_mrr(local * PLANNING_RATES_TO_USD[currency])


def minor_to_usd(amount_minor: int, rate_to_usd: Decimal) -> Decimal:
    """Exact USD value of a minor-unit amount at a 6-decimal rate (at most 8 decimals)."""
    with localcontext(_EXACT):
        return (Decimal(amount_minor).scaleb(-2) * rate_to_usd).quantize(CASH_QUANTUM)


def format_mrr(value: Decimal) -> str:
    return f"{quantize_mrr(value):f}"


def format_cash(value: Decimal) -> str:
    with localcontext(_EXACT):
        return f"{value.quantize(CASH_QUANTUM):f}"
