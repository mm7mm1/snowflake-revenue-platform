"""UTC time helpers. Every timestamp in the generator is timezone-aware UTC with whole seconds."""

from __future__ import annotations

import calendar
from datetime import UTC, date, datetime, time, timedelta

ONE_DAY = timedelta(days=1)


def day_start(day: date) -> datetime:
    return datetime.combine(day, time(), tzinfo=UTC)


def iso(ts: datetime) -> str:
    if ts.tzinfo is None or ts.utcoffset() != timedelta(0):
        raise ValueError(f"timestamp must be UTC: {ts!r}")
    if ts.microsecond:
        raise ValueError(f"timestamp must have second precision: {ts!r}")
    return ts.strftime("%Y-%m-%dT%H:%M:%SZ")


def iso_or_none(ts: datetime | None) -> str | None:
    return None if ts is None else iso(ts)


def parse_iso(value: str) -> datetime:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=UTC)


def add_months(ts: datetime, months: int) -> datetime:
    """Calendar month arithmetic that clamps to the last day of shorter months.

    Billing periods are always computed from the original anchor (anchor + k months), never
    cumulatively, so a 31st anchor does not drift to the 28th after February.
    """
    years, month_index = divmod(ts.month - 1 + months, 12)
    year = ts.year + years
    month = month_index + 1
    day = min(ts.day, calendar.monthrange(year, month)[1])
    return ts.replace(year=year, month=month, day=day)


def month_start(day: date) -> date:
    return day.replace(day=1)


def next_month_start(day: date) -> date:
    return (day.replace(day=28) + timedelta(days=4)).replace(day=1)


def month_range(first: date, last: date) -> list[date]:
    """First days of every month from the month of `first` to the month of `last`."""
    months: list[date] = []
    current = month_start(first)
    while current <= last:
        months.append(current)
        current = next_month_start(current)
    return months


def seconds_between(start: datetime, end: datetime) -> int:
    return int((end - start).total_seconds())
