"""Landing-zone sources and the delivery manifest (docs/specification.md section 2)."""

from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal

from srp.local.errors import PipelineError

FileFormat = Literal["jsonl", "crm_csv", "fx_csv"]
MANIFEST_RELATIVE_PATH = "_manifests/deliveries.jsonl"


@dataclass(frozen=True)
class LandingSource:
    """One landing prefix and the RAW table it loads into (the name is the table name)."""

    name: str
    path_prefix: str
    file_format: FileFormat
    aliases: tuple[str, ...]


BILLING = LandingSource("billing_events", "billing/events/", "jsonl", ("billing",))
USAGE = LandingSource(
    "product_usage_events", "product/usage/", "jsonl", ("usage", "product", "product_usage")
)
CRM = LandingSource("crm_accounts", "crm/accounts/", "crm_csv", ("crm",))
FX = LandingSource("fx_rates", "fx/rates/", "fx_csv", ("fx",))
SOURCES: tuple[LandingSource, ...] = (BILLING, USAGE, CRM, FX)


def resolve_source(name: str) -> LandingSource:
    for source in SOURCES:
        if name == source.name or name in source.aliases:
            return source
    known = ", ".join(s.aliases[0] for s in SOURCES)
    raise ValueError(f"unknown source {name!r}; expected one of: {known}")


def source_for_path(path: str) -> LandingSource | None:
    for source in SOURCES:
        if path.startswith(source.path_prefix):
            return source
    return None


@dataclass(frozen=True)
class Delivery:
    path: str
    source: LandingSource
    delivered_at: datetime | None
    manifest_line: int


@dataclass(frozen=True)
class DeliveryPlan:
    deliveries: list[Delivery]
    ignored_paths: list[str]
    from_manifest: bool


def parse_utc(value: str) -> datetime:
    """Parse an ISO-8601 timestamp; naive values are taken as UTC."""
    parsed = datetime.fromisoformat(value)
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=UTC)
    return parsed.astimezone(UTC)


def plan_deliveries(landing: Path, until: datetime | None = None) -> DeliveryPlan:
    """Deliveries in delivery order, optionally only those delivered at or before `until`.

    The manifest is the simulated object-store event log. Without it the loader falls back to
    a sorted directory listing, which cannot express delivery time.
    """
    if not landing.is_dir():
        raise PipelineError("SOURCE_MISSING", f"landing directory not found: {landing}")
    manifest = landing / MANIFEST_RELATIVE_PATH
    if not manifest.is_file():
        if until is not None:
            raise PipelineError(
                "SOURCE_MISSING", f"--until needs the delivery manifest, not found: {manifest}"
            )
        return _plan_from_listing(landing)

    deliveries: list[Delivery] = []
    ignored: list[str] = []
    with manifest.open(encoding="utf-8") as handle:
        for line_number, line in enumerate(handle, start=1):
            if not line.strip():
                continue
            entry = json.loads(line)
            path = str(entry["path"])
            source = source_for_path(path)
            if source is None:
                ignored.append(path)
                continue
            delivered_at = parse_utc(str(entry["delivered_at"]))
            if until is not None and delivered_at > until:
                continue
            deliveries.append(Delivery(path, source, delivered_at, line_number))
    # Stable sort: the manifest is documented as ordered, ties keep manifest order.
    deliveries.sort(key=lambda d: d.delivered_at or datetime.min.replace(tzinfo=UTC))
    return DeliveryPlan(deliveries, ignored, from_manifest=True)


def _plan_from_listing(landing: Path) -> DeliveryPlan:
    deliveries: list[Delivery] = []
    for source in SOURCES:
        root = landing / source.path_prefix
        if not root.is_dir():
            continue
        suffix = ".jsonl" if source.file_format == "jsonl" else ".csv"
        for file in sorted(p for p in root.rglob(f"*{suffix}") if p.is_file()):
            relative = file.relative_to(landing).as_posix()
            deliveries.append(Delivery(relative, source, None, 0))
    return DeliveryPlan(deliveries, [], from_manifest=False)
