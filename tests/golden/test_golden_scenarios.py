"""Golden scenarios: contract-valid landing files whose replay matches the hand-typed results."""

from __future__ import annotations

import csv
import hashlib
import importlib.util
import json
import sys
from datetime import date
from decimal import Decimal
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest

from srp.contracts import Contracts, validate_landing

GOLDEN = Path(__file__).resolve().parent
LANDING = GOLDEN / "landing"
WINDOW = (date(2024, 1, 1), date(2024, 8, 31))
MONTHLY_COLUMNS = ("opening", "new", "expansion", "contraction", "churn", "reactivation", "closing")


def load_module(name: str, path: Path) -> ModuleType:
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="module")
def oracle() -> ModuleType:
    return load_module("srp_golden_mrr_oracle", GOLDEN / "mrr_oracle.py")


@pytest.fixture(scope="module")
def contracts() -> Contracts:
    return Contracts()


@pytest.fixture(scope="module")
def customer_mrr(oracle: ModuleType, contracts: Contracts) -> dict[str, list[tuple[date, Any]]]:
    events = oracle.load_billing_events(
        LANDING, lambda record: contracts.json_problem("billing", record) is None
    )
    result: dict[str, list[tuple[date, Any]]] = oracle.Replay.from_events(
        events
    ).customer_month_end_mrr(WINDOW[1])
    return result


def read_csv(name: str) -> list[dict[str, str]]:
    with (GOLDEN / name).open(encoding="utf-8", newline="") as handle:
        return list(csv.DictReader(handle))


def tree_hashes(root: Path) -> dict[str, str]:
    return {
        path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def test_landing_files_satisfy_the_contracts(contracts: Contracts) -> None:
    report = validate_landing(LANDING, contracts)
    assert report.invalid_total == 0, report.render()
    assert set(report.sources) == {"billing", "usage", "crm", "fx"}
    assert all(source.records > 0 for source in report.sources.values())


def test_manifest_lists_every_file_in_delivery_order() -> None:
    lines = (LANDING / "_manifests" / "deliveries.jsonl").read_text(encoding="utf-8").splitlines()
    manifest = [json.loads(line) for line in lines]
    stamps = [entry["delivered_at"] for entry in manifest]
    assert stamps == sorted(stamps)
    files = {
        path.relative_to(LANDING).as_posix()
        for path in LANDING.rglob("*")
        if path.is_file() and "_manifests" not in path.parts
    }
    assert {entry["path"] for entry in manifest} == files


def test_customer_month_end_mrr_matches_hand_calculation(
    oracle: ModuleType, customer_mrr: dict[str, list[tuple[date, Any]]]
) -> None:
    actual = [
        {"customer_id": customer_id, "month": month.isoformat(), "mrr_usd": oracle.fmt(value)}
        for customer_id, rows in sorted(customer_mrr.items())
        for month, value in rows
    ]
    assert actual == read_csv("expected_customer_month_end_mrr.csv")


def test_movements_match_hand_calculation(
    oracle: ModuleType, customer_mrr: dict[str, list[tuple[date, Any]]]
) -> None:
    actual = [
        {
            "month": month.isoformat(),
            "customer_id": customer_id,
            "movement_type": kind,
            "amount_usd": oracle.fmt(amount),
        }
        for month, customer_id, kind, amount in oracle.movements(customer_mrr)
    ]
    assert actual == read_csv("expected_mrr_movements.csv")


def test_monthly_summary_matches_hand_calculation(
    oracle: ModuleType, customer_mrr: dict[str, list[tuple[date, Any]]]
) -> None:
    months = oracle.months_between(*WINDOW)
    actual = [
        {
            "month": row["month"].isoformat(),
            **{column: oracle.fmt(row[column]) for column in MONTHLY_COLUMNS},
            "customers": str(row["customers"]),
        }
        for row in oracle.monthly_summary(customer_mrr, months)
    ]
    assert actual == read_csv("expected_mrr_monthly.csv")


def test_hand_typed_files_are_internally_consistent() -> None:
    monthly = read_csv("expected_mrr_monthly.csv")
    customers = read_csv("expected_customer_month_end_mrr.csv")
    movements = read_csv("expected_mrr_movements.csv")
    previous = Decimal(0)
    for row in monthly:
        values = {column: Decimal(row[column]) for column in MONTHLY_COLUMNS}
        assert values["opening"] == previous
        assert values["closing"] == (
            values["opening"]
            + values["new"]
            + values["reactivation"]
            + values["expansion"]
            - values["contraction"]
            - values["churn"]
        )
        month_rows = [c for c in customers if c["month"] == row["month"]]
        assert values["closing"] == sum(Decimal(c["mrr_usd"]) for c in month_rows)
        assert int(row["customers"]) == sum(1 for c in month_rows if Decimal(c["mrr_usd"]) > 0)
        for kind in ("new", "expansion", "contraction", "churn", "reactivation"):
            total = sum(
                Decimal(m["amount_usd"])
                for m in movements
                if m["month"] == row["month"] and m["movement_type"] == kind
            )
            assert values[kind] == total, (row["month"], kind)
        previous = values["closing"]


def test_committed_landing_matches_the_builder(tmp_path: Path) -> None:
    builder = load_module("srp_golden_build_landing", GOLDEN / "build_landing.py")
    builder.build(tmp_path / "landing")
    assert tree_hashes(tmp_path / "landing") == tree_hashes(LANDING)
