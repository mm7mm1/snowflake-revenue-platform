"""Planning rates and exact MRR arithmetic (spec section 5.1)."""

from __future__ import annotations

import csv
from decimal import Decimal
from pathlib import Path

import pytest

from srp.generator.config import PLANNING_RATES_TO_USD
from srp.generator.money import item_mrr_local, item_mrr_usd, minor_to_usd, round_half_up_div

SEED_PATH = Path(__file__).resolve().parents[3] / "dbt" / "seeds" / "fx_planning_rates.csv"


def test_planning_rates_constant() -> None:
    assert dict(PLANNING_RATES_TO_USD) == {
        "USD": Decimal("1.000000"),
        "EUR": Decimal("1.080000"),
        "GBP": Decimal("1.270000"),
    }


def test_planning_rates_match_dbt_seed() -> None:
    if not SEED_PATH.is_file():
        pytest.skip("dbt/seeds/fx_planning_rates.csv does not exist")
    with SEED_PATH.open(encoding="utf-8", newline="") as handle:
        rows = list(csv.DictReader(handle))
    rate_column = next(name for name in rows[0] if name != "currency")
    seed = {row["currency"]: Decimal(row[rate_column]) for row in rows}
    assert seed == dict(PLANNING_RATES_TO_USD)


@pytest.mark.parametrize(
    ("numerator", "denominator", "expected"),
    [(5, 2, 3), (-5, 2, -3), (4, 3, 1), (-4, 3, -1), (313_600, 31, 10_116), (0, 7, 0)],
)
def test_round_half_up_div_rounds_ties_away_from_zero(
    numerator: int, denominator: int, expected: int
) -> None:
    assert round_half_up_div(numerator, denominator) == expected


def test_annual_eur_item_rounds_local_amount_before_conversion() -> None:
    # 49000 * 7 / 12 / 100 = 285.8333333... -> 285.833333; * 1.08 = 308.69999964 -> 308.700000
    assert item_mrr_local(49_000, 7, 0, 12) == Decimal("285.833333")
    assert item_mrr_usd(49_000, 7, 0, 12, "EUR") == Decimal("308.700000")


def test_discounted_monthly_item() -> None:
    assert item_mrr_usd(4_900, 5, 20, 1, "USD") == Decimal("196.000000")
    assert item_mrr_usd(1_500, 3, 0, 1, "GBP") == Decimal("57.150000")


def test_cash_conversion_is_exact() -> None:
    assert minor_to_usd(12_345, Decimal("1.087654")) == Decimal("134.27088630")
