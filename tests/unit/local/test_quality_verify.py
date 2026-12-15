"""Verifier logic: movement derivation, identity, tolerances, model lookup."""

from __future__ import annotations

from datetime import date
from decimal import Decimal
from pathlib import Path

import duckdb
import pytest

from srp.quality.verify import (
    CheckResult,
    VerificationError,
    Warehouse,
    check_customer_mrr,
    check_mrr_identity,
    compare_keyed,
    expected_cohort_retention,
    expected_monthly_rates,
    expected_movements,
    parse_month,
    rate,
    verify_against_truth,
    verify_golden,
)

D = Decimal


def test_parse_month_accepts_common_shapes() -> None:
    assert parse_month("2024-03") == (2024, 3)
    assert parse_month("2024-03-31") == (2024, 3)
    assert parse_month(date(2024, 3, 1)) == (2024, 3)
    with pytest.raises(VerificationError):
        parse_month("March")


def test_expected_movements_follow_spec_5_2() -> None:
    mrr = {
        "cus_1": {
            (2024, 1): D("100"),
            (2024, 2): D("150"),
            (2024, 3): D("120"),
            (2024, 4): D("0"),
            (2024, 5): D("0"),
            (2024, 6): D("80"),
        },
        # Months missing from the input count as zero, as in month-end snapshots.
        "cus_2": {(2024, 2): D("50"), (2024, 4): D("50")},
    }
    assert expected_movements(mrr) == {
        ("cus_1", (2024, 1)): {"new": D("100")},
        ("cus_1", (2024, 2)): {"expansion": D("50")},
        ("cus_1", (2024, 3)): {"contraction": D("30")},
        ("cus_1", (2024, 4)): {"churn": D("120")},
        ("cus_1", (2024, 6)): {"reactivation": D("80")},
        ("cus_2", (2024, 2)): {"new": D("50")},
        ("cus_2", (2024, 4)): {"reactivation": D("50")},
    }


def _monthly(opening, new, react, exp, contr, churn, closing) -> dict[str, Decimal]:
    keys = ("opening", "new", "reactivation", "expansion", "contraction", "churn", "closing")
    return dict(zip(keys, map(D, (opening, new, react, exp, contr, churn, closing)), strict=True))


def test_mrr_identity_detects_both_breaks() -> None:
    good = {
        (2024, 1): _monthly(0, 100, 0, 0, 0, 0, 100),
        (2024, 2): _monthly(100, 0, 0, 50, 0, 0, 150),
    }
    assert check_mrr_identity(good).ok
    bad = {
        (2024, 1): _monthly(0, 100, 0, 0, 0, 0, 100),
        (2024, 2): _monthly(90, 0, 0, 50, 0, 0, 150),
    }
    result = check_mrr_identity(bad)
    assert not result.ok
    assert result.mismatches == 2  # derived closing and opening continuity


def test_customer_mrr_tolerance_and_missing_rows() -> None:
    truth = {"c1": {(2024, 1): D("10.000001"), (2024, 2): D("0")}}
    within = {"c1": {(2024, 1): D("10.000002")}}  # missing zero row is equivalent
    assert check_customer_mrr(truth, within).ok
    outside = {"c1": {(2024, 1): D("10.000003")}}
    result = check_customer_mrr(truth, outside)
    assert not result.ok
    assert "c1/2024-01" in result.diffs[0]


def test_compare_keyed_reports_one_sided_rows() -> None:
    result = compare_keyed("x", {("a",): D(1)}, {("b",): D(2)}, D(0), missing_is_zero=False)
    assert result.mismatches == 2


def test_warehouse_prefers_marts_schema(tmp_path: Path) -> None:
    conn = duckdb.connect(str(tmp_path / "w.duckdb"))
    conn.execute("CREATE SCHEMA marts; CREATE SCHEMA scratch")
    conn.execute("CREATE TABLE scratch.mart_mrr_monthly (x INT)")
    conn.execute("CREATE TABLE marts.mart_mrr_monthly (month DATE, new_mrr_usd DECIMAL(18,6))")
    wh = Warehouse(conn)
    assert wh.relation("mart_mrr_monthly") == '"marts"."mart_mrr_monthly"'
    assert wh.pick("mart_mrr_monthly", ("new_mrr", "new_mrr_usd")) == "new_mrr_usd"
    with pytest.raises(VerificationError, match="none of"):
        wh.pick("mart_mrr_monthly", ("closing_mrr",))
    with pytest.raises(VerificationError, match="run dbt build"):
        wh.relation("mart_revenue_summary_monthly")
    conn.close()


def test_verify_against_truth_needs_a_warehouse(tmp_path: Path) -> None:
    with pytest.raises(VerificationError, match="warehouse not found"):
        verify_against_truth(tmp_path / "missing.duckdb", tmp_path)


def test_verify_golden_compares_expected_csv(tmp_path: Path) -> None:
    db = tmp_path / "g.duckdb"
    conn = duckdb.connect(str(db))
    conn.execute("CREATE SCHEMA intermediate")
    conn.execute(
        "CREATE TABLE intermediate.int_customer_month_end_mrr AS SELECT * FROM (VALUES "
        "('cus_1', DATE '2024-03-01', 196.000000::DECIMAL(38,6)), "
        "('cus_1', DATE '2024-04-01', 245.000000::DECIMAL(38,6)), "
        "('cus_2', DATE '2024-03-01', 10.000000::DECIMAL(38,6))) "
        "t(customer_id, month_start, mrr_usd)"
    )
    conn.close()
    golden = tmp_path / "golden"
    golden.mkdir()
    expected = golden / "expected_customer_month_end_mrr.csv"
    expected.write_text(
        "customer_id,month,mrr_usd\ncus_1,2024-03-01,196.000000\ncus_1,2024-04-01,245.000000\n"
    )
    report = verify_golden(db, golden)
    assert report.ok, report.render()  # cus_2 is not part of the scenario file

    expected.write_text(
        "customer_id,month,mrr_usd\ncus_1,2024-03-01,196.000001\ncus_1,2024-04-01,245.1\n"
    )
    report = verify_golden(db, golden)
    assert not report.ok
    assert report.checks[0].mismatches == 1  # 0.000001 is within tolerance, 0.1 is not
    assert "cus_1/2024-04/mrr_usd: expected 245.1, actual 245.000000" in report.render()


RATE_MRR = {
    "A": {(2024, 1): D("100"), (2024, 2): D("150"), (2024, 3): D("0")},
    "B": {(2024, 2): D("50"), (2024, 3): D("50")},
}


def test_rate_rounds_half_away_from_zero_and_handles_zero_denominator() -> None:
    assert rate(D(1), D(3)) == D("0.333333")
    assert rate(D(2), D(3)) == D("0.666667")
    assert rate(D(1), D(0)) is None


def test_monthly_rates_follow_spec_5_3() -> None:
    rates = expected_monthly_rates(RATE_MRR)
    assert rates[(2024, 1)]["gross_revenue_retention"] is None  # no opening MRR
    feb, mar = rates[(2024, 2)], rates[(2024, 3)]
    assert (feb["logo_churn_rate"], feb["gross_revenue_retention"]) == (D(0), D(1))
    assert feb["net_revenue_retention"] == D("1.5")  # A expands 100 -> 150; B is new
    assert mar["logo_churn_rate"] == D("0.5")  # A churns out of A, B
    assert mar["gross_revenue_retention"] == mar["net_revenue_retention"] == D("0.25")
    assert mar["trailing_12m_net_revenue_retention"] is None  # no base month yet


def test_cohort_retention_follows_spec_5_3() -> None:
    cohorts = expected_cohort_retention(RATE_MRR)
    assert cohorts[((2024, 1), 1)] == {
        "logo_retention_rate": D(1),
        "net_revenue_retention_rate": D("1.5"),
    }
    assert cohorts[((2024, 1), 2)] == {
        "logo_retention_rate": D(0),
        "net_revenue_retention_rate": D(0),
    }
    assert cohorts[((2024, 2), 1)]["net_revenue_retention_rate"] == D(1)
    assert ((2024, 2), 2) not in cohorts  # past the last month


def test_skipped_check_fails() -> None:
    assert not CheckResult("unmapped expected file", 0, skipped_reason="no mart").ok
