"""Validate landing files against the source data contracts in `contracts/`.

JSON Lines sources are checked line by line (INVALID_JSON, then JSON Schema); CSV sources are
checked against the column contracts. Results are counts per source and reason, mirroring
the quarantine codes of the CDC step (docs/specification.md section 3.2).
"""

from __future__ import annotations

import csv
import io
import json
import os
import re
from collections.abc import Iterable
from dataclasses import dataclass, field
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any

from jsonschema import Draft202012Validator, validators
from jsonschema.exceptions import ValidationError
from referencing import Registry, Resource
from referencing.jsonschema import DRAFT202012

INVALID_JSON = "INVALID_JSON"
CONTRACT_VIOLATION = "CONTRACT_VIOLATION"
SOURCE_PREFIXES = {
    "billing": "billing/events/",
    "usage": "product/usage/",
    "crm": "crm/accounts/",
    "fx": "fx/rates/",
}
TIMESTAMP_PATTERN = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")


def _is_json_integer(_checker: object, instance: object) -> bool:
    return isinstance(instance, int) and not isinstance(instance, bool)


# JSON Schema counts 4900.0 as an integer; the CDC gate (spec 3.2) and the minor-unit money
# model do not, so "integer" here means an integer literal, as in the local gate.
StrictValidator: Any = validators.extend(  # type: ignore[no-untyped-call]
    Draft202012Validator,
    type_checker=Draft202012Validator.TYPE_CHECKER.redefine("integer", _is_json_integer),
)


def default_contracts_dir() -> Path:
    """`SRP_CONTRACTS_DIR` if set, else `contracts/` at the repository root."""
    override = os.environ.get("SRP_CONTRACTS_DIR")
    if override:
        return Path(override)
    return Path(__file__).resolve().parents[3] / "contracts"


@dataclass(frozen=True)
class CsvColumn:
    name: str
    type: str
    nullable: bool
    since_version: int
    allowed_values: tuple[str, ...] | None = None
    pattern: str | None = None
    minimum_exclusive: Decimal | None = None

    def check(self, value: str) -> str | None:
        """Return the violated rule, or None when the value satisfies the column contract."""
        if value == "":
            return None if self.nullable else "not_null"
        if self.allowed_values is not None and value not in self.allowed_values:
            return "allowed_values"
        if self.pattern is not None and not re.fullmatch(self.pattern, value):
            return "pattern"
        return _type_problem(self, value)


def _type_problem(column: CsvColumn, value: str) -> str | None:
    try:
        if column.type == "date":
            date.fromisoformat(value)
        elif column.type == "timestamp":
            if not TIMESTAMP_PATTERN.match(value):
                return "type"
            datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
        elif column.type == "decimal":
            number = Decimal(value)
            if not number.is_finite():
                return "type"
            if column.minimum_exclusive is not None and number <= column.minimum_exclusive:
                return "minimum_exclusive"
        elif column.type == "boolean" and value not in ("true", "false"):
            return "type"
    except (ValueError, InvalidOperation):
        return "type"
    return None


@dataclass(frozen=True)
class CsvContract:
    name: str
    columns: tuple[CsvColumn, ...]

    @classmethod
    def load(cls, path: Path) -> CsvContract:
        raw = json.loads(path.read_text(encoding="utf-8"))
        columns = tuple(
            CsvColumn(
                name=item["name"],
                type=item["type"],
                nullable=bool(item["nullable"]),
                since_version=int(item["since_version"]),
                allowed_values=tuple(item["allowed_values"]) if "allowed_values" in item else None,
                pattern=item.get("pattern"),
                minimum_exclusive=(
                    Decimal(item["minimum_exclusive"]) if "minimum_exclusive" in item else None
                ),
            )
            for item in raw["columns"]
        )
        return cls(name=str(raw["contract"]), columns=columns)

    @property
    def base_columns(self) -> list[str]:
        return [column.name for column in self.columns if column.since_version == 1]

    def header_problem(self, header: list[str]) -> str | None:
        base = self.base_columns
        if header[: len(base)] != base:
            return "header_mismatch"
        return None

    def header_drift(self, header: list[str]) -> list[str]:
        known = {column.name: column for column in self.columns}
        drift = []
        for name in header[len(self.base_columns) :]:
            column = known.get(name)
            if column is None:
                drift.append(f"unknown column {name}")
            else:
                drift.append(f"column {name} (v{column.since_version})")
        return drift

    def row_problem(self, header: list[str], row: list[str]) -> str | None:
        if len(row) != len(header):
            return "column_count"
        known = {column.name: column for column in self.columns}
        for name, value in zip(header, row, strict=True):
            column = known.get(name)
            if column is None:
                continue
            problem = column.check(value)
            if problem is not None:
                return f"{name} {problem}"
        return None


def _error_key(error: ValidationError) -> tuple[int, str, str]:
    return (len(error.absolute_path), _json_path(error), str(error.validator))


def _json_path(error: ValidationError) -> str:
    parts: list[str] = []
    for part in error.absolute_path:
        if isinstance(part, int):
            parts.append("[*]")
        else:
            parts.append(f".{part}" if parts else str(part))
    return "".join(parts) or "<root>"


def describe_error(error: ValidationError) -> str:
    path = _json_path(error)
    required = error.validator_value
    if (
        error.validator == "required"
        and isinstance(error.instance, dict)
        and isinstance(required, list)
    ):
        missing = [name for name in required if name not in error.instance]
        return f"{path} required {missing[0] if missing else ''}".rstrip()
    return f"{path} {error.validator}"


class Contracts:
    """Loaded contract set with compiled validators."""

    def __init__(self, root: Path | None = None) -> None:
        self.root = root or default_contracts_dir()
        if not self.root.is_dir():
            raise FileNotFoundError(f"contracts directory not found: {self.root}")
        resources = []
        schemas: dict[str, dict[str, Any]] = {}
        for path in sorted(self.root.rglob("*.schema.json")):
            schema = json.loads(path.read_text(encoding="utf-8"))
            Draft202012Validator.check_schema(schema)
            # Without "$schema", jsonschema keeps StrictValidator when it follows a $ref into
            # another file instead of switching back to the stock 2020-12 validator.
            schema = {key: value for key, value in schema.items() if key != "$schema"}
            resource = Resource.from_contents(schema, default_specification=DRAFT202012)
            resources.append((schema["$id"], resource))
            schemas[path.relative_to(self.root).as_posix()] = schema
        registry: Registry[Any] = Registry().with_resources(resources)
        self.billing = StrictValidator(
            schemas["billing/billing_event.schema.json"], registry=registry
        )
        self.usage = StrictValidator(schemas["product/usage_event.schema.json"], registry=registry)
        self.billing_envelope_fields = frozenset(
            schemas["billing/billing_event.schema.json"]["properties"]
        )
        self.crm = CsvContract.load(self.root / "crm" / "crm_accounts.columns.json")
        self.fx = CsvContract.load(self.root / "fx" / "fx_rates.columns.json")

    def json_problem(self, source: str, record: object) -> str | None:
        validator = self.billing if source == "billing" else self.usage
        errors = sorted(validator.iter_errors(record), key=_error_key)
        if errors:
            return f"{CONTRACT_VIOLATION}: {describe_error(errors[0])}"
        problem = cross_field_problem(source, record) if source == "billing" else None
        return None if problem is None else f"{CONTRACT_VIOLATION}: {problem}"


def _ordered(earlier: object, later: object, *, strict: bool) -> bool:
    """ISO-8601 'Z' timestamps of the contract compare correctly as strings."""
    if not isinstance(earlier, str) or not isinstance(later, str):
        return True
    return earlier < later if strict else earlier <= later


def cross_field_problem(source: str, record: object) -> str | None:
    """Rules of the CDC contract gate (spec 3.2) that compare two values of one record.

    JSON Schema cannot express them, so they live here; the schemas cover every other rule
    of the gate (tests/unit/contracts/test_contract_parity.py).
    """
    if source != "billing" or not isinstance(record, dict):
        return None
    data = record.get("data")
    obj = data.get("object") if isinstance(data, dict) else None
    if not isinstance(obj, dict):
        return None
    problems: list[str] = []
    if record.get("entity_type") == "subscription":
        items = _records(obj.get("items"))
        if len({item.get("billing_interval") for item in items}) > 1:
            problems.append("data.object.items billing_interval differs between items")
        start, end = obj.get("current_period_start"), obj.get("current_period_end")
        if not _ordered(start, end, strict=True):
            problems.append("data.object.current_period_start must be < current_period_end")
        discount = obj.get("discount")
        if isinstance(discount, dict) and not _ordered(
            discount.get("start"), discount.get("end"), strict=True
        ):
            problems.append("data.object.discount.end must be > start")
    if record.get("entity_type") == "invoice":
        for i, line in enumerate(_records(obj.get("lines"))):
            if not _ordered(line.get("period_start"), line.get("period_end"), strict=False):
                problems.append(f"data.object.lines[{i}].period_start must be <= period_end")
    return problems[0] if problems else None


def _records(value: object) -> list[dict[str, Any]]:
    return [v for v in value if isinstance(v, dict)] if isinstance(value, list) else []


@dataclass
class SourceReport:
    source: str
    files: int = 0
    records: int = 0
    valid: int = 0
    invalid: dict[str, int] = field(default_factory=dict)
    drift: dict[str, int] = field(default_factory=dict)

    @property
    def invalid_total(self) -> int:
        return sum(self.invalid.values())

    def add_invalid(self, reason: str, count: int = 1) -> None:
        self.invalid[reason] = self.invalid.get(reason, 0) + count

    def add_drift(self, note: str, count: int = 1) -> None:
        self.drift[note] = self.drift.get(note, 0) + count

    def merge(self, other: SourceReport) -> None:
        self.files += other.files
        self.records += other.records
        self.valid += other.valid
        for reason, count in other.invalid.items():
            self.add_invalid(reason, count)
        for note, count in other.drift.items():
            self.add_drift(note, count)

    def to_dict(self) -> dict[str, Any]:
        return {
            "source": self.source,
            "files": self.files,
            "records": self.records,
            "valid": self.valid,
            "invalid": dict(sorted(self.invalid.items())),
            "drift": dict(sorted(self.drift.items())),
        }


@dataclass
class ValidationReport:
    sources: dict[str, SourceReport] = field(default_factory=dict)

    @property
    def invalid_total(self) -> int:
        return sum(report.invalid_total for report in self.sources.values())

    def to_dict(self) -> dict[str, Any]:
        return {name: report.to_dict() for name, report in sorted(self.sources.items())}

    def render(self) -> str:
        lines = [f"{'source':<8} {'files':>7} {'records':>9} {'valid':>9} {'invalid':>8}"]
        for name, report in sorted(self.sources.items()):
            lines.append(
                f"{name:<8} {report.files:>7} {report.records:>9} {report.valid:>9} "
                f"{report.invalid_total:>8}"
            )
            lines.extend(
                f"  invalid {reason}: {count}" for reason, count in sorted(report.invalid.items())
            )
            lines.extend(
                f"  drift   {note}: {count}" for note, count in sorted(report.drift.items())
            )
        return "\n".join(lines)


def source_of(relative_path: str) -> str | None:
    for source, prefix in SOURCE_PREFIXES.items():
        if relative_path.startswith(prefix):
            return source
    return None


def check_json_line(contracts: Contracts, source: str, raw: bytes) -> tuple[str | None, Any]:
    """Return (reason, parsed record); reason None means the record satisfies the contract."""
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return INVALID_JSON, None
    try:
        record = json.loads(text)
    except json.JSONDecodeError:
        return INVALID_JSON, None
    return contracts.json_problem(source, record), record


def validate_json_lines(contracts: Contracts, source: str, lines: Iterable[bytes]) -> SourceReport:
    report = SourceReport(source=source, files=1)
    for raw in lines:
        report.records += 1
        reason, record = check_json_line(contracts, source, raw.rstrip(b"\r\n"))
        if reason is not None:
            report.add_invalid(reason)
            continue
        report.valid += 1
        if source == "billing":
            report.add_drift(f"schema_version={record['schema_version']}")
            for name in record:
                if name not in contracts.billing_envelope_fields:
                    report.add_drift(f"unknown envelope field {name}")
    return report


def validate_csv_text(contracts: Contracts, source: str, text: str) -> SourceReport:
    contract = contracts.crm if source == "crm" else contracts.fx
    report = SourceReport(source=source, files=1)
    rows = list(csv.reader(io.StringIO(text, newline=""), strict=True))
    if not rows:
        report.add_invalid(f"{CONTRACT_VIOLATION}: empty file")
        return report
    header, body = rows[0], rows[1:]
    report.records = len(body)
    problem = contract.header_problem(header)
    if problem is not None:
        report.add_invalid(f"{CONTRACT_VIOLATION}: {problem}", max(1, len(body)))
        return report
    for note in contract.header_drift(header):
        report.add_drift(note)
    for row in body:
        row_problem = contract.row_problem(header, row)
        if row_problem is None:
            report.valid += 1
        else:
            report.add_invalid(f"{CONTRACT_VIOLATION}: {row_problem}")
    return report


def validate_file(contracts: Contracts, path: Path, source: str) -> SourceReport:
    if source in ("billing", "usage"):
        with path.open("rb") as handle:
            return validate_json_lines(contracts, source, handle)
    try:
        text = path.read_text(encoding="utf-8")
        return validate_csv_text(contracts, source, text)
    except (UnicodeDecodeError, csv.Error) as exc:
        report = SourceReport(source=source, files=1)
        report.add_invalid(f"{CONTRACT_VIOLATION}: unreadable csv ({type(exc).__name__})")
        return report


def validate_landing(landing: Path, contracts: Contracts | None = None) -> ValidationReport:
    contracts = contracts or Contracts()
    if not landing.is_dir():
        raise FileNotFoundError(f"landing directory not found: {landing}")
    report = ValidationReport()
    for path in sorted(p for p in landing.rglob("*") if p.is_file()):
        relative = path.relative_to(landing).as_posix()
        source = source_of(relative)
        if source is None:
            continue
        file_report = validate_file(contracts, path, source)
        report.sources.setdefault(source, SourceReport(source=source)).merge(file_report)
    return report
