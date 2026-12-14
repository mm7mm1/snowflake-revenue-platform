"""Ground truth (spec section 9), computed from simulation state rather than emitted JSON."""

from __future__ import annotations

import bisect
from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal

from srp.generator.fx import FxResult
from srp.generator.landing import AnomalyRecord
from srp.generator.model import SubscriptionState
from srp.generator.money import format_cash, format_mrr, item_mrr_usd, minor_to_usd
from srp.generator.simulator import SimulationResult
from srp.generator.timeutil import day_start, month_range, next_month_start

MRR_STATUSES = ("active", "past_due")
ZERO = Decimal(0)


def subscription_mrr_usd(state: SubscriptionState | None, t_d: datetime) -> Decimal:
    """MRR of a subscription state evaluated at t_d (the midnight that ends day d)."""
    if state is None or state.status not in MRR_STATUSES:
        return ZERO
    discount_applies = (
        state.discount_start is not None
        and state.discount_start < t_d
        and (state.discount_end is None or state.discount_end >= t_d)
    )
    percent_off = state.percent_off if discount_applies else 0
    return sum(
        (
            item_mrr_usd(
                item.unit_amount, item.quantity, percent_off, item.interval_months, state.currency
            )
            for item in state.items
        ),
        ZERO,
    )


@dataclass(frozen=True)
class CustomerMonth:
    customer_id: str
    month: date
    mrr_usd: Decimal


def month_end_cutoff(month: date, horizon: datetime) -> datetime:
    """t_d for the last day of `month`; a partial final month is evaluated at the window end."""
    return min(day_start(next_month_start(month)), horizon)


def customer_month_end_mrr(sim: SimulationResult) -> list[CustomerMonth]:
    end_month = sim.config.end
    times = {sid: [s.occurred_at for s in history] for sid, history in sim.sub_history.items()}
    rows: list[CustomerMonth] = []
    for customer_id in sorted(sim.customers):
        customer = sim.customers[customer_id]
        for month in month_range(customer.created_at.date(), end_month):
            cutoff = month_end_cutoff(month, sim.horizon)
            total = ZERO
            for sub_id in sim.customer_subscriptions[customer_id]:
                history = sim.sub_history.get(sub_id, [])
                index = bisect.bisect_left(times.get(sub_id, []), cutoff)
                total += subscription_mrr_usd(history[index - 1] if index else None, cutoff)
            rows.append(CustomerMonth(customer_id, month, total))
    return rows


def monthly_cash(sim: SimulationResult, fx: FxResult) -> list[tuple[str, str, str, str]]:
    """Invoiced (non-void, by invoice_date), collected (succeeded payments) and refunds at spot."""
    months = month_range(sim.config.start, sim.config.end)
    invoiced = {month: ZERO for month in months}
    collected = {month: ZERO for month in months}
    refunds = {month: ZERO for month in months}

    def add(bucket: dict[date, Decimal], ts: datetime, amount: int, currency: str) -> None:
        month = ts.date().replace(day=1)
        if month in bucket:
            bucket[month] += minor_to_usd(amount, fx.spot_rate(currency, ts.date()))

    for invoice in sim.invoices.values():
        if invoice.status != "void":
            add(invoiced, invoice.invoice_date, invoice.total, invoice.currency)
    for payment in sim.payments.values():
        if payment.status == "succeeded":
            add(collected, payment.attempted_at, payment.amount, payment.currency)
    for refund in sim.refunds:
        add(refunds, refund.refunded_at, refund.amount, refund.currency)
    return [
        (
            month.isoformat(),
            format_cash(invoiced[month]),
            format_cash(collected[month]),
            format_cash(refunds[month]),
        )
        for month in months
    ]


def payment_attempts_monthly(sim: SimulationResult) -> list[tuple[str, str, str]]:
    months = month_range(sim.config.start, sim.config.end)
    attempts = dict.fromkeys(months, 0)
    failed = dict.fromkeys(months, 0)
    for payment in sim.payments.values():
        month = payment.attempted_at.date().replace(day=1)
        attempts[month] += 1
        if payment.status == "failed":
            failed[month] += 1
    return [(month.isoformat(), str(attempts[month]), str(failed[month])) for month in months]


def anomaly_rows(records: list[AnomalyRecord]) -> list[tuple[str, str, str, str]]:
    return sorted(record.row() for record in records)


def scenario_rows(sim: SimulationResult, corrected_customers: set[str]) -> list[tuple[str, str]]:
    rows = [(customer_id, tag) for customer_id, tags in sim.scenarios.items() for tag in tags]
    rows.extend((customer_id, "historical_correction") for customer_id in corrected_customers)
    return sorted(set(rows))


def customer_month_rows(rows: list[CustomerMonth]) -> list[tuple[str, str, str]]:
    return [(row.customer_id, row.month.isoformat(), format_mrr(row.mrr_usd)) for row in rows]
