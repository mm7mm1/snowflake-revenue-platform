"""In-memory representation of landing files, the delivery manifest and anomaly records."""

from __future__ import annotations

import csv
import io
from dataclasses import dataclass, field
from datetime import datetime, timedelta

from srp.generator.timeutil import iso

SOURCE_PREFIXES = {
    "billing": "billing/events",
    "usage": "product/usage",
    "crm": "crm/accounts",
    "fx": "fx/rates",
}

EXPECTED_HANDLING = {
    "DUPLICATE_EVENT": "dedup_event_id_first_delivered_wins",
    "DELAYED_EVENT": "order_by_occurred_at_entity_version",
    "OUT_OF_ORDER_WITHIN_FILE": "order_by_occurred_at_entity_version",
    "INVALID_JSON": "quarantine_invalid_json",
    "CONTRACT_VIOLATION": "quarantine_contract_violation",
    "HISTORICAL_CORRECTION": "exclude_superseded_event",
    "LATE_FILE": "load_and_recompute_history",
    "DUPLICATE_FILE": "skip_already_loaded_file",
    "RENAMED_REDELIVERY": "load_rows_dedup_event_id",
    "SCHEMA_DRIFT": "absorb_and_report_drift",
    "FX_RESTATEMENT": "latest_published_at_wins",
}


@dataclass
class Line:
    """One physical JSONL line. `event_id` is kept for anomaly bookkeeping only."""

    text: str
    event_id: str | None
    schema_version: int | None = None


@dataclass(eq=False)
class LandingFile:
    source: str
    name: str
    delivered_at: datetime
    lines: list[Line] = field(default_factory=list)
    csv_header: list[str] | None = None
    csv_rows: list[list[str]] = field(default_factory=list)

    @property
    def path(self) -> str:
        prefix = SOURCE_PREFIXES[self.source]
        return f"{prefix}/date={self.delivered_at.date().isoformat()}/{self.name}"

    @property
    def records(self) -> int:
        return len(self.csv_rows) if self.csv_header is not None else len(self.lines)

    def content(self) -> str:
        if self.csv_header is not None:
            buffer = io.StringIO()
            writer = csv.writer(buffer, lineterminator="\n", quoting=csv.QUOTE_MINIMAL)
            writer.writerow(self.csv_header)
            writer.writerows(self.csv_rows)
            return buffer.getvalue()
        return "".join(f"{line.text}\n" for line in self.lines)


@dataclass(eq=False)
class Redelivery:
    """The same object key delivered again (`DUPLICATE_FILE`), `offset_seconds` after the file."""

    file: LandingFile
    offset_seconds: int

    @property
    def delivered_at(self) -> datetime:
        return self.file.delivered_at + timedelta(seconds=self.offset_seconds)


@dataclass(eq=False)
class AnomalyRecord:
    anomaly_type: str
    file: LandingFile
    event_id: str = ""

    def row(self) -> tuple[str, str, str, str]:
        return (
            self.anomaly_type,
            self.file.path,
            self.event_id,
            EXPECTED_HANDLING[self.anomaly_type],
        )


@dataclass
class Delivery:
    files: list[LandingFile] = field(default_factory=list)
    redeliveries: list[Redelivery] = field(default_factory=list)
    anomalies: list[AnomalyRecord] = field(default_factory=list)

    def extend(self, other: Delivery) -> None:
        self.files.extend(other.files)
        self.redeliveries.extend(other.redeliveries)
        self.anomalies.extend(other.anomalies)

    def manifest_entries(self) -> list[dict[str, object]]:
        entries: list[tuple[datetime, str, int, dict[str, object]]] = []
        for order, file in enumerate(self.files):
            entries.append((file.delivered_at, file.path, order, _entry(file, file.delivered_at)))
        for order, redelivery in enumerate(self.redeliveries, start=len(self.files)):
            when = redelivery.delivered_at
            entries.append((when, redelivery.file.path, order, _entry(redelivery.file, when)))
        entries.sort(key=lambda entry: (entry[0], entry[1], entry[2]))
        return [entry[3] for entry in entries]


def _entry(file: LandingFile, delivered_at: datetime) -> dict[str, object]:
    return {
        "path": file.path,
        "delivered_at": iso(delivered_at),
        "source": file.source,
        "records": file.records,
    }


def sample_count(rate: float, population: int) -> int:
    """Deterministic anomaly count: at least one whenever the rate and population are positive."""
    if rate <= 0 or population <= 0:
        return 0
    return min(population, max(1, round(rate * population)))
