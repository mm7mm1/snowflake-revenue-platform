"""Compare the dbt marts in the local DuckDB warehouse with independent oracles.

Oracles: the generator's ground truth (`data/truth/`, spec section 9), which is computed from
the simulation state and not from events, and the hand-calculated golden scenarios
(`tests/golden/expected_*.csv`, spec section 7).

Tolerances: customer month-end MRR 0.000001 USD (both sides round to 6 decimals per item);
monthly cash 0.01 USD per month (spot-rate conversion and rounding order may differ); the
MRR identity is checked exactly. Rates (monthly and trailing-12-month GRR/NRR, logo churn,
cohort retention, payment failure rate) are recomputed here in plain Python from the truth
files with the spec 5.3/5.4 formulas, not from mart columns, and compared at 0.000001: both
sides round the same exact decimal ratio half away from zero to 6 places, so they agree
exactly unless an input differs, and one unit of the last place absorbs a rounding-boundary
flip caused by an MRR difference within the MRR tolerance.
"""

from __future__ import annotations

import csv
from collections import defaultdict
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass, field
from datetime import date, datetime
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from pathlib import Path
from typing import Final

import duckdb

Month = tuple[int, int]
MRR_TOLERANCE: Final = Decimal("0.000001")
CASH_TOLERANCE: Final = Decimal("0.01")
RATE_TOLERANCE: Final = Decimal("0.000001")
_RATE_QUANTUM: Final = Decimal("0.000001")
MAX_DIFFS: Final = 10
MOVEMENTS: Final[tuple[str, ...]] = ("new", "reactivation", "expansion", "contraction", "churn")
_ZERO: Final = Decimal(0)
_DBT_SCHEMA_PREFERENCE: Final = ("marts", "core", "intermediate", "staging", "main")
_NON_DBT_SCHEMAS: Final = frozenset({"raw", "clean", "quarantine", "ops", "information_schema"})


class VerificationError(RuntimeError):
    """The warehouse cannot be verified (missing model, unknown column layout)."""


# --- values ---------------------------------------------------------------------------------


def parse_month(value: object) -> Month:
    """Normalise a month key: date/datetime, 'YYYY-MM', 'YYYY-MM-DD' or an ISO timestamp."""
    if isinstance(value, datetime | date):
        return (value.year, value.month)
    text = str(value).strip()
    try:
        return (int(text[0:4]), int(text[5:7]))
    except ValueError as exc:
        raise VerificationError(f"cannot read month from {value!r}") from exc


def month_label(month: Month) -> str:
    return f"{month[0]:04d}-{month[1]:02d}"


def previous_month(month: Month) -> Month:
    year, number = month
    return (year - 1, 12) if number == 1 else (year, number - 1)


def to_decimal(value: object) -> Decimal:
    if value is None or value == "":
        return _ZERO
    if isinstance(value, Decimal):
        return value
    try:
        return Decimal(str(value))
    except InvalidOperation as exc:
        raise VerificationError(f"not a number: {value!r}") from exc


# --- report ---------------------------------------------------------------------------------


@dataclass
class CheckResult:
    name: str
    compared: int
    diffs: list[str] = field(default_factory=list)
    mismatches: int = 0
    skipped_reason: str | None = None

    @property
    def ok(self) -> bool:
        # A skipped check is a failure: an oracle that silently does not run proves nothing.
        return self.skipped_reason is None and self.mismatches == 0

    def add_diff(self, text: str) -> None:
        self.mismatches += 1
        if len(self.diffs) < MAX_DIFFS:
            self.diffs.append(text)

    def render(self) -> str:
        if self.skipped_reason is not None:
            return f"SKIP {self.name}: {self.skipped_reason}"
        status = "PASS" if self.ok else "FAIL"
        head = f"{status} {self.name}: {self.compared} compared, {self.mismatches} mismatched"
        return "\n".join([head, *(f"     {d}" for d in self.diffs)])


@dataclass
class VerificationReport:
    title: str
    checks: list[CheckResult] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return bool(self.checks) and all(c.ok for c in self.checks)

    def render(self) -> str:
        verdict = "OK" if self.ok else "MISMATCH"
        return "\n".join([f"[srp] {self.title}: {verdict}", *(c.render() for c in self.checks)])


def compare_keyed(
    name: str,
    expected: Mapping[tuple[str, ...], Decimal],
    actual: Mapping[tuple[str, ...], Decimal],
    tolerance: Decimal,
    *,
    missing_is_zero: bool = True,
) -> CheckResult:
    """Full outer comparison of two keyed numeric maps."""
    result = CheckResult(name, 0)
    for key in sorted(set(expected) | set(actual)):
        if not missing_is_zero and (key not in expected or key not in actual):
            side = "expected only" if key in expected else "actual only"
            result.compared += 1
            result.add_diff(f"{'/'.join(key)}: {side}")
            continue
        exp = expected.get(key, _ZERO)
        act = actual.get(key, _ZERO)
        result.compared += 1
        if abs(exp - act) > tolerance:
            result.add_diff(f"{'/'.join(key)}: expected {exp}, actual {act}, diff {act - exp}")
    return result


# --- movements (spec section 5.2) -----------------------------------------------------------


def expected_movements(
    customer_mrr: Mapping[str, Mapping[Month, Decimal]],
) -> dict[tuple[str, Month], dict[str, Decimal]]:
    """Customer-month movements implied by month-end MRR, per spec section 5.2."""
    movements: dict[tuple[str, Month], dict[str, Decimal]] = {}
    for customer, by_month in customer_mrr.items():
        had_mrr = False
        for month in sorted(by_month):
            prev = by_month.get(previous_month(month), _ZERO)
            curr = by_month[month]
            amounts: dict[str, Decimal] = {}
            if prev == 0 and curr > 0:
                amounts["reactivation" if had_mrr else "new"] = curr
            elif prev > 0 and curr > prev:
                amounts["expansion"] = curr - prev
            elif prev > 0 and 0 < curr < prev:
                amounts["contraction"] = prev - curr
            elif prev > 0 and curr == 0:
                amounts["churn"] = prev
            if amounts:
                movements[(customer, month)] = amounts
            had_mrr = had_mrr or curr > 0
    return movements


# --- warehouse access -----------------------------------------------------------------------


class Warehouse:
    """Read-only access to dbt relations by model name, whatever schema dbt put them in."""

    def __init__(self, conn: duckdb.DuckDBPyConnection) -> None:
        self.conn = conn
        rows = conn.execute(
            "SELECT table_schema, table_name FROM information_schema.tables"
        ).fetchall()
        self._relations: dict[str, list[str]] = defaultdict(list)
        for schema, table in rows:
            if str(schema).lower() not in _NON_DBT_SCHEMAS:
                self._relations[str(table).lower()].append(str(schema))

    def has(self, model: str) -> bool:
        return model in self._relations

    def relation(self, model: str) -> str:
        schemas = self._relations.get(model)
        if not schemas:
            raise VerificationError(f"model {model} not found in the warehouse; run dbt build")

        def rank(schema: str) -> tuple[int, str]:
            lowered = schema.lower()
            for i, preferred in enumerate(_DBT_SCHEMA_PREFERENCE):
                if lowered == preferred or lowered.endswith(f"_{preferred}"):
                    return (i, lowered)
            return (len(_DBT_SCHEMA_PREFERENCE), lowered)

        schema = sorted(schemas, key=rank)[0]
        return f'"{schema}"."{model}"'

    def columns(self, model: str) -> list[str]:
        relation = self.relation(model)
        return [str(r[0]).lower() for r in self.conn.execute(f"DESCRIBE {relation}").fetchall()]

    def pick(self, model: str, candidates: Sequence[str]) -> str:
        available = self.columns(model)
        for name in candidates:
            if name in available:
                return name
        raise VerificationError(
            f"{model}: none of {list(candidates)} found; columns are {available}"
        )

    def rows(self, model: str, columns: Sequence[str]) -> list[tuple[object, ...]]:
        select = ", ".join(f'"{c}"' for c in columns)
        return self.conn.execute(f"SELECT {select} FROM {self.relation(model)}").fetchall()  # noqa: S608


# Column-name candidates; the first one present wins. Kept short on purpose: an unknown
# layout fails loudly instead of being guessed.
MONTH_COLUMNS: Final = ("month", "month_start", "date_month", "month_start_date", "month_end")
CUSTOMER_MRR_COLUMNS: Final = ("mrr_usd", "customer_mrr_usd", "month_end_mrr_usd")
MOVEMENT_COLUMNS: Final[dict[str, tuple[str, ...]]] = {
    "opening": ("opening_mrr_usd", "opening_mrr"),
    "new": ("new_mrr_usd", "new_mrr"),
    "reactivation": ("reactivation_mrr_usd", "reactivation_mrr"),
    "expansion": ("expansion_mrr_usd", "expansion_mrr"),
    "contraction": ("contraction_mrr_usd", "contraction_mrr"),
    "churn": ("churn_mrr_usd", "churned_mrr_usd", "churn_mrr", "churned_mrr"),
    "closing": ("closing_mrr_usd", "closing_mrr", "mrr_usd"),
}
CASH_COLUMNS: Final[dict[str, tuple[str, ...]]] = {
    "invoiced_usd": ("invoiced_usd", "invoiced_amount_usd"),
    "collected_usd": ("collected_usd", "collected_cash_usd", "cash_collected_usd"),
    "refunds_usd": ("refunds_usd", "refunded_usd", "refund_amount_usd"),
}
ATTEMPT_COLUMNS: Final[dict[str, tuple[str, ...]]] = {
    "attempts": ("attempts", "payment_attempts", "total_attempts"),
    "failed_attempts": ("failed_attempts", "failed_payment_attempts"),
}


def read_customer_mrr(wh: Warehouse) -> dict[str, dict[Month, Decimal]]:
    model = "int_customer_month_end_mrr"
    month_col = wh.pick(model, MONTH_COLUMNS)
    mrr_col = wh.pick(model, CUSTOMER_MRR_COLUMNS)
    result: dict[str, dict[Month, Decimal]] = defaultdict(dict)
    for customer, month, mrr in wh.rows(model, ["customer_id", month_col, mrr_col]):
        result[str(customer)][parse_month(month)] = to_decimal(mrr)
    return result


def read_monthly(
    wh: Warehouse, model: str, columns: Mapping[str, Sequence[str]]
) -> dict[Month, dict[str, Decimal]]:
    month_col = wh.pick(model, MONTH_COLUMNS)
    picked = {key: wh.pick(model, candidates) for key, candidates in columns.items()}
    result: dict[Month, dict[str, Decimal]] = {}
    for row in wh.rows(model, [month_col, *picked.values()]):
        month = parse_month(row[0])
        if month in result:
            raise VerificationError(f"{model}: more than one row for {month_label(month)}")
        result[month] = {key: to_decimal(v) for key, v in zip(picked, row[1:], strict=True)}
    return result


def read_customer_movements(wh: Warehouse) -> dict[tuple[str, Month], dict[str, Decimal]]:
    """mart_mrr_movements in wide (one amount column per movement) or long layout."""
    model = "mart_mrr_movements"
    month_col = wh.pick(model, MONTH_COLUMNS)
    columns = wh.columns(model)
    result: dict[tuple[str, Month], dict[str, Decimal]] = defaultdict(dict)
    wide = all(any(c in columns for c in MOVEMENT_COLUMNS[m]) for m in MOVEMENTS)
    if wide:
        picked = {m: wh.pick(model, MOVEMENT_COLUMNS[m]) for m in MOVEMENTS}
        for row in wh.rows(model, ["customer_id", month_col, *picked.values()]):
            amounts = {m: to_decimal(v) for m, v in zip(picked, row[2:], strict=True)}
            amounts = {m: v for m, v in amounts.items() if v != 0}
            if amounts:
                result[(str(row[0]), parse_month(row[1]))] = amounts
        return result
    amount_col = wh.pick(model, ("movement_mrr_usd", "amount_usd", "mrr_change_usd"))
    for customer, month, kind, amount in wh.rows(
        model, ["customer_id", month_col, "movement_type", amount_col]
    ):
        key = _normalise_movement(str(kind))
        if key is not None and to_decimal(amount) != 0:
            result[(str(customer), parse_month(month))][key] = abs(to_decimal(amount))
    return result


def _normalise_movement(kind: str) -> str | None:
    lowered = kind.lower()
    if lowered in ("churn", "churned", "voluntary_churn", "involuntary_churn"):
        return "churn"
    if lowered in ("reactivated",):
        return "reactivation"
    return lowered if lowered in MOVEMENTS else None


# --- truth ----------------------------------------------------------------------------------


def _read_csv(path: Path) -> list[dict[str, str]]:
    if not path.is_file():
        raise VerificationError(f"ground truth file not found: {path}")
    with path.open(newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def read_truth_customer_mrr(truth: Path) -> dict[str, dict[Month, Decimal]]:
    result: dict[str, dict[Month, Decimal]] = defaultdict(dict)
    for row in _read_csv(truth / "customer_month_end_mrr.csv"):
        result[row["customer_id"]][parse_month(row["month"])] = to_decimal(row["mrr_usd"])
    return result


def read_truth_monthly(path: Path, columns: Iterable[str]) -> dict[Month, dict[str, Decimal]]:
    names = list(columns)
    return {
        parse_month(row["month"]): {c: to_decimal(row[c]) for c in names} for row in _read_csv(path)
    }


# --- checks ---------------------------------------------------------------------------------


def check_customer_mrr(
    expected: Mapping[str, Mapping[Month, Decimal]], actual: Mapping[str, Mapping[Month, Decimal]]
) -> CheckResult:
    def flatten(data: Mapping[str, Mapping[Month, Decimal]]) -> dict[tuple[str, ...], Decimal]:
        return {(c, month_label(m)): v for c, months in data.items() for m, v in months.items()}

    return compare_keyed(
        "customer month-end MRR vs truth (tolerance 0.000001)",
        flatten(expected),
        flatten(actual),
        MRR_TOLERANCE,
    )


def check_mrr_identity(monthly: Mapping[Month, Mapping[str, Decimal]]) -> CheckResult:
    """closing = opening + new + reactivation + expansion - contraction - churn, exactly, and
    opening(m) = closing(m-1)."""
    result = CheckResult("MRR identity in mart_mrr_monthly (exact)", 0)
    previous_closing: Decimal | None = None
    for month in sorted(monthly):
        row = monthly[month]
        result.compared += 1
        derived = (
            row["opening"]
            + row["new"]
            + row["reactivation"]
            + row["expansion"]
            - row["contraction"]
            - row["churn"]
        )
        if derived != row["closing"]:
            result.add_diff(f"{month_label(month)}: closing {row['closing']} != derived {derived}")
        if previous_closing is not None and row["opening"] != previous_closing:
            result.add_diff(
                f"{month_label(month)}: opening {row['opening']} != previous closing "
                f"{previous_closing}"
            )
        previous_closing = row["closing"]
    return result


def check_monthly_movements(
    truth_mrr: Mapping[str, Mapping[Month, Decimal]],
    monthly: Mapping[Month, Mapping[str, Decimal]],
) -> CheckResult:
    """Monthly closing MRR and movement totals vs the same quantities derived from truth."""
    expected: dict[tuple[str, ...], Decimal] = defaultdict(lambda: _ZERO)
    for months in truth_mrr.values():
        for month, value in months.items():
            expected[(month_label(month), "closing")] += value
    for (_, month), amounts in expected_movements(truth_mrr).items():
        for kind, amount in amounts.items():
            expected[(month_label(month), kind)] += amount
    actual: dict[tuple[str, ...], Decimal] = {
        (month_label(month), kind): row[kind]
        for month, row in monthly.items()
        for kind in (*MOVEMENTS, "closing")
    }
    return compare_keyed(
        "mart_mrr_monthly closing and movements vs truth (tolerance 0.000001)",
        dict(expected),
        actual,
        MRR_TOLERANCE,
    )


def check_customer_movements(
    truth_mrr: Mapping[str, Mapping[Month, Decimal]],
    actual: Mapping[tuple[str, Month], Mapping[str, Decimal]],
) -> CheckResult:
    def flatten(
        data: Mapping[tuple[str, Month], Mapping[str, Decimal]],
    ) -> dict[tuple[str, ...], Decimal]:
        return {
            (customer, month_label(month), kind): amount
            for (customer, month), amounts in data.items()
            for kind, amount in amounts.items()
        }

    return compare_keyed(
        "mart_mrr_movements per customer-month vs truth (tolerance 0.000001)",
        flatten(expected_movements(truth_mrr)),
        flatten(actual),
        MRR_TOLERANCE,
    )


def check_monthly_values(
    name: str,
    expected: Mapping[Month, Mapping[str, Decimal]],
    actual: Mapping[Month, Mapping[str, Decimal]],
    tolerance: Decimal,
) -> CheckResult:
    def flatten(data: Mapping[Month, Mapping[str, Decimal]]) -> dict[tuple[str, ...], Decimal]:
        return {(month_label(m), k): v for m, row in data.items() for k, v in row.items()}

    return compare_keyed(name, flatten(expected), flatten(actual), tolerance)


# --- rates (spec sections 5.3 and 5.4) -------------------------------------------------------


def rate(numerator: Decimal, denominator: Decimal) -> Decimal | None:
    """Exact ratio rounded half away from zero to 6 places; None for a zero denominator."""
    if denominator == 0:
        return None
    return (numerator / denominator).quantize(_RATE_QUANTUM, rounding=ROUND_HALF_UP)


def add_month(month: Month, months: int) -> Month:
    index = month[0] * 12 + month[1] - 1 + months
    return (index // 12, index % 12 + 1)


def expected_monthly_rates(
    customer_mrr: Mapping[str, Mapping[Month, Decimal]],
) -> dict[Month, dict[str, Decimal | None]]:
    """Logo churn, monthly GRR/NRR and trailing-12-month GRR/NRR per month (spec 5.3)."""
    months = sorted({m for by_month in customer_mrr.values() for m in by_month})
    movements = expected_movements(customer_mrr)
    result: dict[Month, dict[str, Decimal | None]] = {}
    for month in months:
        prev = previous_month(month)
        base = add_month(month, -12)
        opening = churn = contraction = expansion = t12_base = t12_now = t12_capped = _ZERO
        opening_customers = churned_customers = 0
        for customer, by_month in customer_mrr.items():
            opening_mrr = by_month.get(prev, _ZERO)
            if opening_mrr > 0:
                opening += opening_mrr
                opening_customers += 1
            amounts = movements.get((customer, month), {})
            churn += amounts.get("churn", _ZERO)
            contraction += amounts.get("contraction", _ZERO)
            expansion += amounts.get("expansion", _ZERO)
            churned_customers += 1 if "churn" in amounts else 0
            base_mrr = by_month.get(base, _ZERO)
            if base_mrr > 0:
                now = by_month.get(month, _ZERO)
                t12_base += base_mrr
                t12_now += now
                t12_capped += min(now, base_mrr)
        result[month] = {
            "logo_churn_rate": rate(Decimal(churned_customers), Decimal(opening_customers)),
            "gross_revenue_retention": rate(opening - churn - contraction, opening),
            "net_revenue_retention": rate(opening - churn - contraction + expansion, opening),
            "trailing_12m_net_revenue_retention": rate(t12_now, t12_base),
            "trailing_12m_gross_revenue_retention": rate(t12_capped, t12_base),
        }
    return result


def expected_cohort_retention(
    customer_mrr: Mapping[str, Mapping[Month, Decimal]],
) -> dict[tuple[Month, int], dict[str, Decimal | None]]:
    """Logo and net revenue retention per cohort month and months since cohort (spec 5.3)."""
    last = max((m for by_month in customer_mrr.values() for m in by_month), default=None)
    cohorts: dict[Month, list[str]] = defaultdict(list)
    for customer, by_month in customer_mrr.items():
        active = [m for m, v in by_month.items() if v > 0]
        if active:
            cohorts[min(active)].append(customer)
    result: dict[tuple[Month, int], dict[str, Decimal | None]] = {}
    for cohort, customers in cohorts.items():
        start_mrr = sum((customer_mrr[c][cohort] for c in customers), _ZERO)
        k = 0
        while last is not None and add_month(cohort, k) <= last:
            month = add_month(cohort, k)
            values = [customer_mrr[c].get(month, _ZERO) for c in customers]
            retained = sum(1 for v in values if v > 0)
            result[(cohort, k)] = {
                "logo_retention_rate": rate(Decimal(retained), Decimal(len(customers))),
                "net_revenue_retention_rate": rate(sum(values, _ZERO), start_mrr),
            }
            k += 1
    return result


def _compare_rates(
    name: str,
    expected: Mapping[tuple[str, ...], Decimal | None],
    actual: Mapping[tuple[str, ...], Decimal | None],
) -> CheckResult:
    """Keyed comparison where None (undefined rate) must match None."""
    result = CheckResult(name, 0)
    for key in sorted(set(expected) | set(actual)):
        result.compared += 1
        if key not in expected or key not in actual:
            side = "expected only" if key in expected else "actual only"
            result.add_diff(f"{'/'.join(key)}: {side}")
            continue
        exp, act = expected[key], actual[key]
        if exp is None or act is None:
            if exp is not act:
                result.add_diff(f"{'/'.join(key)}: expected {exp}, actual {act}")
        elif abs(exp - act) > RATE_TOLERANCE:
            result.add_diff(f"{'/'.join(key)}: expected {exp}, actual {act}, diff {act - exp}")
    return result


def _optional_decimal(value: object) -> Decimal | None:
    return None if value is None else to_decimal(value)


def check_monthly_rates(
    truth_mrr: Mapping[str, Mapping[Month, Decimal]], wh: Warehouse
) -> CheckResult:
    columns = (
        "logo_churn_rate",
        "gross_revenue_retention",
        "net_revenue_retention",
        "trailing_12m_net_revenue_retention",
        "trailing_12m_gross_revenue_retention",
    )
    expected: dict[tuple[str, ...], Decimal | None] = {
        (month_label(month), column): values[column]
        for month, values in expected_monthly_rates(truth_mrr).items()
        for column in columns
    }
    actual: dict[tuple[str, ...], Decimal | None] = {
        (month_label(parse_month(row[0])), column): _optional_decimal(value)
        for row in wh.rows("mart_mrr_monthly", ["month_start", *columns])
        for column, value in zip(columns, row[1:], strict=True)
    }
    return _compare_rates(
        "mart_mrr_monthly logo churn, GRR, NRR, T12M GRR/NRR vs truth (tolerance 0.000001)",
        expected,
        actual,
    )


def check_cohort_retention(
    truth_mrr: Mapping[str, Mapping[Month, Decimal]], wh: Warehouse
) -> CheckResult:
    def flatten(
        data: Mapping[tuple[Month, int], Mapping[str, Decimal | None]],
    ) -> dict[tuple[str, ...], Decimal | None]:
        return {
            (month_label(cohort), str(k), metric): value
            for (cohort, k), metrics in data.items()
            for metric, value in metrics.items()
        }

    actual: dict[tuple[Month, int], dict[str, Decimal | None]] = {}
    columns = ["logo_retention_rate", "net_revenue_retention_rate"]
    for row in wh.rows(
        "mart_customer_retention", ["cohort_month", "months_since_cohort", *columns]
    ):
        actual[(parse_month(row[0]), int(str(row[1])))] = {
            column: _optional_decimal(value) for column, value in zip(columns, row[2:], strict=True)
        }
    return _compare_rates(
        "mart_customer_retention logo and net revenue retention vs truth (tolerance 0.000001)",
        flatten(expected_cohort_retention(truth_mrr)),
        flatten(actual),
    )


def check_payment_failure_rate(attempts_path: Path, wh: Warehouse) -> CheckResult:
    expected: dict[tuple[str, ...], Decimal | None] = {
        (month_label(month), "payment_failure_rate"): rate(
            values["failed_attempts"], values["attempts"]
        )
        for month, values in read_truth_monthly(
            attempts_path, ("attempts", "failed_attempts")
        ).items()
    }
    actual: dict[tuple[str, ...], Decimal | None] = {
        (month_label(parse_month(month)), "payment_failure_rate"): _optional_decimal(value)
        for month, value in wh.rows(
            "mart_payment_health_monthly", ["month_start", "payment_failure_rate"]
        )
    }
    return _compare_rates("payment failure rate vs truth (tolerance 0.000001)", expected, actual)


def verify_against_truth(db_path: Path, truth: Path) -> VerificationReport:
    """Exit-code friendly verification of the local marts against generator ground truth."""
    report = VerificationReport(f"verify-local {db_path} against {truth}")
    if not db_path.is_file():
        raise VerificationError(f"warehouse not found: {db_path}")
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        conn.execute("SET TimeZone = 'UTC'")
        wh = Warehouse(conn)
        truth_mrr = read_truth_customer_mrr(truth)
        report.checks.append(check_customer_mrr(truth_mrr, read_customer_mrr(wh)))
        monthly = read_monthly(wh, "mart_mrr_monthly", MOVEMENT_COLUMNS)
        report.checks.append(check_mrr_identity(monthly))
        report.checks.append(check_monthly_movements(truth_mrr, monthly))
        report.checks.append(check_customer_movements(truth_mrr, read_customer_movements(wh)))
        cash_truth = read_truth_monthly(truth / "monthly_cash.csv", CASH_COLUMNS)
        cash = read_monthly(wh, "mart_revenue_summary_monthly", CASH_COLUMNS)
        report.checks.append(
            check_monthly_values(
                "monthly cash vs truth (tolerance 0.01 per month)", cash_truth, cash, CASH_TOLERANCE
            )
        )
        report.checks.append(check_monthly_rates(truth_mrr, wh))
        report.checks.append(check_cohort_retention(truth_mrr, wh))
        attempts_path = truth / "payment_attempts_monthly.csv"
        attempts = read_monthly(wh, "mart_payment_health_monthly", ATTEMPT_COLUMNS)
        report.checks.append(
            check_monthly_values(
                "payment attempts vs truth (exact)",
                read_truth_monthly(attempts_path, ATTEMPT_COLUMNS),
                attempts,
                _ZERO,
            )
        )
        report.checks.append(check_payment_failure_rate(attempts_path, wh))
    finally:
        conn.close()
    return report


# --- golden scenarios (spec section 7) ------------------------------------------------------


@dataclass(frozen=True)
class GoldenSpec:
    """How one hand-calculated expected_*.csv maps onto a model.

    `values` maps expected-file columns to model column candidates. Only the month range
    covered by the file is compared, because the warehouse may extend past the scenario
    window when as_of_date is later.
    """

    model: str
    keys: tuple[str, ...]
    values: Mapping[str, tuple[str, ...]]


GOLDEN_SPECS: Final[dict[str, GoldenSpec]] = {
    "expected_customer_month_end_mrr.csv": GoldenSpec(
        "int_customer_month_end_mrr", ("customer_id", "month"), {"mrr_usd": CUSTOMER_MRR_COLUMNS}
    ),
    "expected_mrr_monthly.csv": GoldenSpec(
        "mart_mrr_monthly",
        ("month",),
        {
            **{key: MOVEMENT_COLUMNS[key] for key in ("opening", *MOVEMENTS, "closing")},
            "customers": ("closing_customers", "customers"),
        },
    ),
}
GOLDEN_MOVEMENTS_FILE: Final = "expected_mrr_movements.csv"


def _month_window(rows: Iterable[Mapping[str, str]]) -> tuple[Month, Month]:
    months = [parse_month(r["month"]) for r in rows]
    if not months:
        raise VerificationError("golden file has no rows")
    return min(months), max(months)


def compare_golden_file(wh: Warehouse, path: Path) -> CheckResult:
    rows = _read_csv(path)
    first, last = _month_window(rows)
    if path.name == GOLDEN_MOVEMENTS_FILE:
        expected: dict[tuple[str, ...], Decimal] = {
            (
                r["customer_id"],
                month_label(parse_month(r["month"])),
                r["movement_type"],
            ): to_decimal(r["amount_usd"])
            for r in rows
        }
        actual: dict[tuple[str, ...], Decimal] = {
            (customer, month_label(month), kind): amount
            for (customer, month), amounts in read_customer_movements(wh).items()
            if first <= month <= last
            for kind, amount in amounts.items()
        }
        name = f"golden {path.name} vs mart_mrr_movements (tolerance {MRR_TOLERANCE})"
        return compare_keyed(name, expected, actual, MRR_TOLERANCE)

    spec = GOLDEN_SPECS.get(path.name)
    if spec is None:
        return CheckResult(path.name, 0, skipped_reason="no mapping to a verified model")
    month_col = wh.pick(spec.model, MONTH_COLUMNS)
    picked = {key: wh.pick(spec.model, candidates) for key, candidates in spec.values.items()}
    model_keys = [month_col if k == "month" else k for k in spec.keys]

    def key_of(values: Sequence[object]) -> tuple[str, ...]:
        return tuple(
            month_label(parse_month(v)) if k == "month" else str(v)
            for k, v in zip(spec.keys, values, strict=True)
        )

    expected_flat: dict[tuple[str, ...], Decimal] = {}
    for r in rows:
        key = key_of([r[k] for k in spec.keys])
        for column in picked:
            expected_flat[(*key, column)] = to_decimal(r[column])
    actual_flat: dict[tuple[str, ...], Decimal] = {}
    month_position = spec.keys.index("month")
    customers = {r["customer_id"] for r in rows} if "customer_id" in spec.keys else None
    for row in wh.rows(spec.model, [*model_keys, *picked.values()]):
        key = key_of(row[: len(model_keys)])
        month = parse_month(row[month_position])
        if not first <= month <= last:
            continue
        if customers is not None and key[spec.keys.index("customer_id")] not in customers:
            continue
        for column, value in zip(picked, row[len(model_keys) :], strict=True):
            actual_flat[(*key, column)] = to_decimal(value)
    name = f"golden {path.name} vs {spec.model} (tolerance {MRR_TOLERANCE})"
    return compare_keyed(name, expected_flat, actual_flat, MRR_TOLERANCE)


def verify_golden(db_path: Path, golden_dir: Path) -> VerificationReport:
    report = VerificationReport(f"verify-golden {db_path} against {golden_dir}")
    files = sorted(golden_dir.glob("expected_*.csv"))
    if not files:
        raise VerificationError(f"no expected_*.csv files in {golden_dir}")
    if not db_path.is_file():
        raise VerificationError(f"warehouse not found: {db_path}")
    conn = duckdb.connect(str(db_path), read_only=True)
    try:
        conn.execute("SET TimeZone = 'UTC'")
        wh = Warehouse(conn)
        for path in files:
            report.checks.append(compare_golden_file(wh, path))
        if wh.has("mart_mrr_monthly"):
            monthly = read_monthly(wh, "mart_mrr_monthly", MOVEMENT_COLUMNS)
            report.checks.append(check_mrr_identity(monthly))
    finally:
        conn.close()
    return report
