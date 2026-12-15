"""Spot FX rates (spec section 2.4): an integer random walk in micro-units, weekdays only."""

from __future__ import annotations

import random
from dataclasses import dataclass
from datetime import date, timedelta
from decimal import Decimal

from srp.generator.config import GeneratorConfig
from srp.generator.landing import AnomalyRecord, Delivery, LandingFile, sample_count
from srp.generator.timeutil import ONE_DAY, day_start, iso

FX_HEADER = ["rate_date", "currency", "rate_to_usd", "published_at"]
# Starting level and mean-reversion target in micro-units (rate * 10^6).
WALKS = {"EUR": (1_085_000, 1_090_000), "GBP": (1_265_000, 1_270_000)}
PUBLISH_HOUR = 16


@dataclass
class FxResult:
    delivery: Delivery
    # Final (post-restatement) rate per weekday, which is what "latest published_at wins" yields.
    final_rates: dict[tuple[str, date], Decimal]
    first_rate_date: date

    def spot_rate(self, currency: str, day: date) -> Decimal:
        """Rate for a calendar day, forward-filled from the last weekday at or before it."""
        if currency == "USD":
            return Decimal("1.000000")
        current = day
        while current >= self.first_rate_date:
            rate = self.final_rates.get((currency, current))
            if rate is not None:
                return rate
            current -= ONE_DAY
        raise KeyError(f"no {currency} rate on or before {day}")


def _micro(value: int) -> Decimal:
    return Decimal(value).scaleb(-6)


def _rate_dates(config: GeneratorConfig) -> list[date]:
    first = config.start
    while first.weekday() >= 5:
        first -= ONE_DAY
    dates = []
    current = first
    while current <= config.end:
        if current.weekday() < 5:
            dates.append(current)
        current += ONE_DAY
    return dates


def simulate_fx(config: GeneratorConfig, rng: random.Random) -> FxResult:
    dates = _rate_dates(config)
    final: dict[tuple[str, date], int] = {}
    for currency, (level, target) in WALKS.items():
        rate = level
        for rate_date in dates:
            rate += rng.randint(-3_500, 3_500) + (target - rate) // 40
            final[(currency, rate_date)] = rate

    files: list[LandingFile] = []
    published: dict[tuple[str, date], int] = dict(final)
    restated: list[tuple[str, date, int]] = []
    anomalies = config.anomalies
    if anomalies is not None:
        candidates = [(c, d) for d in dates[:-3] for c in WALKS]
        for currency, rate_date in sorted(
            rng.sample(candidates, sample_count(anomalies.fx_restatement, len(candidates)))
        ):
            basis_points = rng.randint(20, 200) * rng.choice((-1, 1))
            true_rate = final[(currency, rate_date)]
            published[(currency, rate_date)] = true_rate + true_rate * basis_points // 10_000
            restated.append((currency, rate_date, rng.randint(1, 3)))

    by_date: dict[date, LandingFile] = {}
    for rate_date in dates:
        published_at = day_start(rate_date) + timedelta(hours=PUBLISH_HOUR)
        file = LandingFile(
            source="fx",
            name=f"fx_rates_{rate_date:%Y%m%d}.csv",
            delivered_at=published_at + timedelta(minutes=30, seconds=rng.randint(0, 900)),
            csv_header=list(FX_HEADER),
        )
        for currency in WALKS:
            file.csv_rows.append(
                [
                    rate_date.isoformat(),
                    currency,
                    f"{_micro(published[(currency, rate_date)]):f}",
                    iso(published_at),
                ]
            )
        by_date[rate_date] = file
        files.append(file)

    delivery = Delivery(files=files)
    index_of = {rate_date: index for index, rate_date in enumerate(dates)}
    for currency, rate_date, lag in restated:
        carrier_date = dates[index_of[rate_date] + lag]
        carrier = by_date[carrier_date]
        carrier.csv_rows.append(
            [
                rate_date.isoformat(),
                currency,
                f"{_micro(final[(currency, rate_date)]):f}",
                iso(day_start(carrier_date) + timedelta(hours=PUBLISH_HOUR)),
            ]
        )
        delivery.anomalies.append(AnomalyRecord("FX_RESTATEMENT", carrier))

    return FxResult(
        delivery=delivery,
        final_rates={key: _micro(value) for key, value in final.items()},
        first_rate_date=dates[0],
    )
