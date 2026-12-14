"""Shared test helpers: landing-zone builder, spec-shaped event factories, DuckDB fixtures."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import duckdb
import pytest

from srp.local.db import connect

REPO_ROOT = Path(__file__).resolve().parents[1]
FIXTURE_LANDING = REPO_ROOT / "tests" / "unit" / "local" / "fixtures" / "landing"
DBT_PROJECT_DIR = REPO_ROOT / "dbt"


# --- spec-shaped records (docs/specification.md section 2) -------------------------------


class RecordFactory:
    """Builders for spec-shaped records; exposed to tests through the `make` fixture."""

    @staticmethod
    def billing_event(
        event_id: str,
        event_type: str,
        entity_id: str,
        obj: dict[str, Any],
        *,
        occurred_at: str = "2024-03-01T10:00:00Z",
        emitted_at: str | None = None,
        entity_version: int = 1,
        supersedes_event_id: str | None = None,
        schema_version: int = 1,
    ) -> str:
        entity_type = event_type.split(".", 1)[0]
        envelope = {
            "event_id": event_id,
            "event_type": event_type,
            "schema_version": schema_version,
            "occurred_at": occurred_at,
            "emitted_at": emitted_at or occurred_at,
            "entity_type": entity_type,
            "entity_id": entity_id,
            "entity_version": entity_version,
            "supersedes_event_id": supersedes_event_id,
            "data": {"object": obj, "previous_attributes": {}},
        }
        return json.dumps(envelope, separators=(",", ":"))

    @staticmethod
    def subscription_obj(
        subscription_id: str = "sub_000001", quantity: int = 5, status: str = "active"
    ) -> dict[str, Any]:
        return {
            "subscription_id": subscription_id,
            "customer_id": "cus_000001",
            "status": status,
            "currency": "EUR",
            "items": [
                {
                    "item_id": f"si_{subscription_id[4:]}_1",
                    "price_id": "price_growth_month_eur_v1",
                    "plan_code": "growth",
                    "billing_interval": "month",
                    "unit_amount": 4900,
                    "quantity": quantity,
                }
            ],
            "discount": None,
            "trial_start": None,
            "trial_end": None,
            "current_period_start": "2024-03-01T00:00:00Z",
            "current_period_end": "2024-04-01T00:00:00Z",
            "cancel_at_period_end": False,
            "canceled_at": None,
            "ended_at": None,
            "cancellation_reason": None,
            "start_date": "2024-03-01T00:00:00Z",
            "created_at": "2024-03-01T00:00:00Z",
        }

    @staticmethod
    def price_obj(unit_amount: int = 4900) -> dict[str, Any]:
        return {
            "price_id": "price_growth_month_eur_v1",
            "product_id": "prod_growth",
            "plan_code": "growth",
            "plan_name": "Growth",
            "plan_tier": 2,
            "billing_interval": "month",
            "currency": "EUR",
            "unit_amount": unit_amount,
            "active": True,
            "created_at": "2024-01-01T00:00:00Z",
        }

    @staticmethod
    def customer_obj() -> dict[str, Any]:
        return {
            "customer_id": "cus_000001",
            "crm_account_id": "ACC-000001",
            "email": "billing.000001@example.com",
            "name": "Customer 000001",
            "currency": "EUR",
            "country_code": "DE",
            "created_at": "2024-03-01T09:00:00Z",
        }

    @staticmethod
    def invoice_obj(amount: int = 24500, quantity: int = 5) -> dict[str, Any]:
        return {
            "invoice_id": "in_000001",
            "customer_id": "cus_000001",
            "subscription_id": "sub_000001",
            "currency": "EUR",
            "status": "open",
            "billing_reason": "subscription_create",
            "invoice_date": "2024-03-01T10:00:00Z",
            "due_date": "2024-03-01T10:00:00Z",
            "period_start": "2024-03-01T00:00:00Z",
            "period_end": "2024-04-01T00:00:00Z",
            "lines": [
                {
                    "line_id": "il_000001_1",
                    "line_type": "subscription",
                    "price_id": "price_growth_month_eur_v1",
                    "plan_code": "growth",
                    "quantity": quantity,
                    "amount": amount,
                    "discount_amount": 0,
                    "period_start": "2024-03-01T00:00:00Z",
                    "period_end": "2024-04-01T00:00:00Z",
                    "description": f"{quantity} x Growth (monthly)",
                }
            ],
            "subtotal": amount,
            "discount_total": 0,
            "total": amount,
            "amount_paid": 0,
            "amount_remaining": amount,
            "attempt_count": 0,
            "next_payment_attempt": "2024-03-01T11:00:00Z",
        }

    @staticmethod
    def payment_obj(amount: int = 24500) -> dict[str, Any]:
        return {
            "payment_id": "py_000001",
            "invoice_id": "in_000001",
            "customer_id": "cus_000001",
            "amount": amount,
            "currency": "EUR",
            "status": "succeeded",
            "failure_code": None,
            "attempt_number": 1,
            "attempted_at": "2024-03-01T11:00:00Z",
        }

    @staticmethod
    def refund_obj(amount: int = 2450) -> dict[str, Any]:
        return {
            "refund_id": "re_000001",
            "payment_id": "py_000001",
            "invoice_id": "in_000001",
            "customer_id": "cus_000001",
            "amount": amount,
            "currency": "EUR",
            "reason": "service_issue",
            "refunded_at": "2024-03-10T12:00:00Z",
        }

    @staticmethod
    def usage_event(event_id: str, event_name: str = "login", minute: int = 0) -> str:
        stamp = f"2024-03-01T10:{minute:02d}:00Z"
        return json.dumps(
            {
                "event_id": event_id,
                "event_name": event_name,
                "occurred_at": stamp,
                "received_at": stamp,
                "customer_id": "cus_000001",
                "user_id": "usr_000001_01",
                "properties": {"feature": "reports", "client": {"platform": "web"}},
            },
            separators=(",", ":"),
        )

    CRM_V1_HEADER = (
        "account_id,account_name,billing_customer_id,segment,industry,country_code,region,"
        "owner_email,employee_band,is_deleted,modified_at"
    )

    @staticmethod
    def crm_row(account: int = 1, segment: str = "SMB") -> str:
        return (
            f"ACC-{account:06d},Account {account:06d},cus_{account:06d},{segment},Software,DE,EMEA,"
            f"owner.{account:06d}@example.com,11-50,false,2024-03-01T00:00:00Z"
        )


# --- landing builder ------------------------------------------------------------------------


@dataclass
class LandingBuilder:
    """Writes files and manifest lines in the layout of spec section 2."""

    root: Path
    manifest: list[dict[str, Any]] = field(default_factory=list)

    def add(
        self,
        path: str,
        content: str | bytes | list[str],
        delivered_at: str,
        *,
        write: bool = True,
    ) -> str:
        if isinstance(content, list):
            content = "".join(line + "\n" for line in content)
        data = content.encode("utf-8") if isinstance(content, str) else content
        target = self.root / path
        if write:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        lines = [line for line in target.read_bytes().split(b"\n") if line.strip()]
        records = len(lines) - (1 if path.endswith(".csv") else 0)
        source = path.split("/", 1)[0]
        self.manifest.append(
            {"path": path, "delivered_at": delivered_at, "source": source, "records": records}
        )
        self.flush()
        return path

    def redeliver(self, path: str, delivered_at: str) -> None:
        """Same name delivered again (the object store keeps the current content)."""
        self.add(path, b"", delivered_at, write=False)

    def flush(self) -> None:
        manifest_path = self.root / "_manifests" / "deliveries.jsonl"
        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(
            "".join(json.dumps(entry) + "\n" for entry in self.manifest), encoding="utf-8"
        )


@pytest.fixture
def make() -> type[RecordFactory]:
    return RecordFactory


@pytest.fixture
def landing(tmp_path: Path) -> LandingBuilder:
    return LandingBuilder(tmp_path / "landing")


@pytest.fixture
def fixture_landing(tmp_path: Path) -> Path:
    """A writable copy of the static fixture landing zone."""
    target = tmp_path / "fixture_landing"
    shutil.copytree(FIXTURE_LANDING, target)
    return target


@pytest.fixture
def warehouse(tmp_path: Path) -> Iterator[duckdb.DuckDBPyConnection]:
    conn = connect(tmp_path / "warehouse.duckdb")
    try:
        yield conn
    finally:
        conn.close()


# --- availability of other workstreams (e2e) ------------------------------------------------


def srp_command() -> list[str]:
    return [sys.executable, "-c", "import sys; from srp.cli import main; sys.exit(main())"]


def generator_available() -> bool:
    try:
        result = subprocess.run(
            [*srp_command(), "generate", "--help"], capture_output=True, check=False, timeout=60
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0


def dbt_available() -> bool:
    return (DBT_PROJECT_DIR / "dbt_project.yml").is_file()


@pytest.fixture(scope="session")
def requires_generator() -> None:
    if not generator_available():
        pytest.skip("`srp generate` is not available yet (generator workstream not landed)")


@pytest.fixture(scope="session")
def requires_dbt() -> None:
    if not dbt_available():
        pytest.skip("dbt/dbt_project.yml does not exist yet (dbt workstream not landed)")
