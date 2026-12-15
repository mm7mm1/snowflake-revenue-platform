"""Orchestration: simulate, deliver, write landing files and ground truth."""

from __future__ import annotations

import csv
import random
import shutil
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from pathlib import Path

from srp.generator.config import GeneratorConfig
from srp.generator.crm import build_crm_delivery
from srp.generator.delivery import deliver_billing, deliver_usage
from srp.generator.fx import simulate_fx
from srp.generator.landing import Delivery
from srp.generator.model import dumps
from srp.generator.simulator import simulate
from srp.generator.truth import (
    anomaly_rows,
    customer_month_end_mrr,
    customer_month_rows,
    monthly_cash,
    payment_attempts_monthly,
    scenario_rows,
)
from srp.generator.usage import simulate_usage

LANDING_SUBDIRS = ("billing", "product", "crm", "fx", "_manifests")
MANIFEST_PATH = "_manifests/deliveries.jsonl"
TRUTH_FILES = {
    "customer_month_end_mrr.csv": ("customer_id", "month", "mrr_usd"),
    "monthly_cash.csv": ("month", "invoiced_usd", "collected_usd", "refunds_usd"),
    "payment_attempts_monthly.csv": ("month", "attempts", "failed_attempts"),
    "anomalies.csv": ("anomaly_type", "file", "event_id", "expected_handling"),
    "scenario_catalog.csv": ("customer_id", "scenario"),
}


@dataclass(frozen=True)
class GenerationSummary:
    customers: int
    billing_events: int
    usage_events: int
    files: int
    manifest_entries: int
    anomalies: int


def _seeded(config: GeneratorConfig, stream: str) -> random.Random:
    # Independent named streams: changing anomaly rates never changes business events.
    return random.Random(f"srp:{config.seed}:{stream}")


def prepare_outputs(landing: Path, truth: Path, clean: bool) -> None:
    """Refuse to mix runs; with `clean`, remove only paths this generator owns."""
    owned = [landing / name for name in LANDING_SUBDIRS] + [truth / name for name in TRUTH_FILES]
    existing = [path for path in owned if path.exists()]
    if existing and not clean:
        raise FileExistsError(
            f"output already exists ({existing[0]}); rerun with --clean to replace generated data"
        )
    for path in existing:
        if path.is_dir():
            shutil.rmtree(path)
        else:
            path.unlink()


def _write_csv(path: Path, header: Sequence[str], rows: Iterable[Sequence[str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(header)
        writer.writerows(rows)


def write_landing(landing: Path, delivery: Delivery) -> int:
    paths = [file.path for file in delivery.files]
    if len(paths) != len(set(paths)):
        raise RuntimeError("two landing files share one path")
    for file in sorted(delivery.files, key=lambda f: f.path):
        target = landing / file.path
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("w", encoding="utf-8", newline="") as handle:
            handle.write(file.content())
    entries = delivery.manifest_entries()
    manifest = landing / MANIFEST_PATH
    manifest.parent.mkdir(parents=True, exist_ok=True)
    with manifest.open("w", encoding="utf-8", newline="") as handle:
        handle.writelines(f"{dumps(entry)}\n" for entry in entries)
    return len(entries)


def generate(
    config: GeneratorConfig, landing: Path, truth: Path, clean: bool = False
) -> GenerationSummary:
    prepare_outputs(landing, truth, clean)
    sim = simulate(config)
    fx = simulate_fx(config, _seeded(config, "fx"))
    usage_events = simulate_usage(sim, _seeded(config, "usage"))

    billing = deliver_billing(sim.events, config, _seeded(config, "delivery-billing"))
    delivery = Delivery()
    delivery.extend(billing.delivery)
    delivery.extend(deliver_usage(usage_events, config, _seeded(config, "delivery-usage")))
    delivery.extend(build_crm_delivery(sim.crm_versions, config, _seeded(config, "crm")))
    delivery.extend(fx.delivery)

    manifest_entries = write_landing(landing, delivery)
    _write_csv(
        truth / "customer_month_end_mrr.csv",
        TRUTH_FILES["customer_month_end_mrr.csv"],
        customer_month_rows(customer_month_end_mrr(sim)),
    )
    _write_csv(truth / "monthly_cash.csv", TRUTH_FILES["monthly_cash.csv"], monthly_cash(sim, fx))
    _write_csv(
        truth / "payment_attempts_monthly.csv",
        TRUTH_FILES["payment_attempts_monthly.csv"],
        payment_attempts_monthly(sim),
    )
    anomalies = anomaly_rows(delivery.anomalies)
    _write_csv(truth / "anomalies.csv", TRUTH_FILES["anomalies.csv"], anomalies)
    _write_csv(
        truth / "scenario_catalog.csv",
        TRUTH_FILES["scenario_catalog.csv"],
        scenario_rows(sim, billing.corrected_customers),
    )
    return GenerationSummary(
        customers=len(sim.customers),
        billing_events=len(sim.events),
        usage_events=len(usage_events),
        files=len(delivery.files),
        manifest_entries=manifest_entries,
        anomalies=len(anomalies),
    )
