"""Delivery simulator: turns clean business events into landing files and injects the
delivery anomalies of docs/specification.md section 2.5.

The clean event stream is never modified in place. Every injected anomaly is recorded with
the file it landed in, so ground truth (anomalies.csv) lists exactly what was injected.
Anomaly counts are max(1, round(rate * population)) so every anomaly type is present in
every profile whenever its rate is positive.
"""

from __future__ import annotations

import copy
import json
import random
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta
from typing import Any

from srp.generator.config import AnomalyRates, GeneratorConfig
from srp.generator.landing import (
    AnomalyRecord,
    Delivery,
    LandingFile,
    Line,
    Redelivery,
    sample_count,
)
from srp.generator.model import BillingEvent, UsageEvent, dumps
from srp.generator.timeutil import ONE_DAY, day_start

MAX_LINES_PER_FILE = 5_000
JsonDict = dict[str, Any]
Corruptor = Callable[[JsonDict, random.Random, str], JsonDict]


@dataclass
class BillingDelivery:
    delivery: Delivery
    corrected_customers: set[str] = field(default_factory=set)


class _IdFactory:
    def __init__(self, prefix: str, rng: random.Random, taken: set[str]) -> None:
        self.prefix = prefix
        self.rng = rng
        self.taken = taken

    def __call__(self) -> str:
        while True:
            candidate = f"{self.prefix}{self.rng.getrandbits(64):016x}"
            if candidate not in self.taken:
                self.taken.add(candidate)
                return candidate


# ----------------------------------------------------------------------------- billing


def deliver_billing(
    events: list[BillingEvent], config: GeneratorConfig, rng: random.Random
) -> BillingDelivery:
    horizon = day_start(config.end) + ONE_DAY
    rates = config.anomalies
    new_id = _IdFactory("evt_", rng, {event.event_id for event in events})
    records = list(events)
    superseded: list[BillingEvent] = []
    result = BillingDelivery(Delivery())
    if rates is not None:
        records, superseded = _inject_corrections(records, rates, rng, horizon, new_id)
        result.corrected_customers = {e.customer_id for e in superseded if e.customer_id}

    files = _batch_billing(records, rng)
    delivery = result.delivery
    delivery.files = files
    if rates is not None:
        anomalies = delivery.anomalies
        _delay_events(files, rates.delayed_event, rng, anomalies)
        primary = {line.event_id: file for file in files for line in file.lines if line.event_id}
        for event in superseded:
            anomalies.append(
                AnomalyRecord("HISTORICAL_CORRECTION", primary[event.event_id], event.event_id)
            )
        _duplicate_events(files, rates.duplicate_event, rng, anomalies)
        _invalid_json(files, rates.invalid_json, rng, anomalies)
        _contract_violations(
            files,
            rates.contract_violation,
            rng,
            anomalies,
            corrupt=_corrupt_billing,
            new_id=new_id,
        )
        _shuffle_files(files, rates.shuffled_file, rng, anomalies)
        _late_files(files, rates.late_file, rng, anomalies)
        _redeliver_files(delivery, rates.duplicate_file, rng)
        _renamed_redeliveries(delivery, rates.renamed_redelivery, rng)
    _record_schema_drift(delivery)
    return result


def _late_emission(
    occurred_at: datetime, days: int, rng: random.Random, horizon: datetime
) -> datetime:
    emitted = occurred_at + timedelta(days=days, seconds=rng.randint(0, 86_399))
    return min(emitted, horizon - timedelta(seconds=rng.randint(60, 3_600)))


def _perturb(obj: JsonDict, rng: random.Random) -> JsonDict:
    wrong = copy.deepcopy(obj)
    wrong["items"][0]["quantity"] += rng.randint(1, 5)
    return wrong


def _inject_corrections(
    records: list[BillingEvent],
    rates: AnomalyRates,
    rng: random.Random,
    horizon: datetime,
    new_id: _IdFactory,
) -> tuple[list[BillingEvent], list[BillingEvent]]:
    """Historical corrections: the original slot carries a wrong snapshot under a new event_id;
    the true event (same event_id as in the clean stream) is re-emitted much later with
    supersedes_event_id pointing at the wrong one. Some corrections form a two-step chain.
    """
    latest = horizon - timedelta(days=6)
    eligible = [
        index
        for index, event in enumerate(records)
        if event.event_type in ("subscription.created", "subscription.updated")
        and event.occurred_at < latest
    ]
    chosen = sorted(rng.sample(eligible, sample_count(rates.correction, len(eligible))))
    output = list(records)
    extra: list[BillingEvent] = []
    superseded: list[BillingEvent] = []
    for index in chosen:
        truth = records[index]
        wrong = truth.clone(event_id=new_id(), obj=_perturb(truth.obj, rng))
        output[index] = wrong
        superseded.append(wrong)
        previous = wrong
        delay_days = rng.randint(5, 30)
        if rng.random() < rates.correction_chain_share:
            middle = truth.clone(
                event_id=new_id(),
                obj=_perturb(truth.obj, rng),
                supersedes_event_id=wrong.event_id,
                emitted_at=_late_emission(truth.occurred_at, delay_days, rng, horizon),
            )
            extra.append(middle)
            superseded.append(middle)
            previous = middle
            delay_days += rng.randint(1, 10)
        extra.append(
            truth.clone(
                supersedes_event_id=previous.event_id,
                emitted_at=max(
                    previous.emitted_at,
                    _late_emission(truth.occurred_at, delay_days, rng, horizon),
                ),
            )
        )
    return output + extra, superseded


def _batch_billing(records: list[BillingEvent], rng: random.Random) -> list[LandingFile]:
    """One export per emission day, delivered shortly after midnight UTC the next day."""
    by_day: dict[date, list[BillingEvent]] = {}
    for event in records:
        by_day.setdefault(event.emitted_at.date(), []).append(event)
    files: list[LandingFile] = []
    for day in sorted(by_day):
        day_events = sorted(by_day[day], key=lambda event: (event.emitted_at, event.event_id))
        delivered_at = day_start(day + ONE_DAY) + timedelta(minutes=5, seconds=rng.randint(0, 900))
        for part, start in enumerate(range(0, len(day_events), MAX_LINES_PER_FILE)):
            file = LandingFile("billing", _billing_name(delivered_at, part), delivered_at)
            file.lines = [
                Line(event.to_json(), event.event_id, event.schema_version)
                for event in day_events[start : start + MAX_LINES_PER_FILE]
            ]
            files.append(file)
    return files


def _billing_name(delivered_at: datetime, part: int) -> str:
    return f"billing_events_{delivered_at:%Y%m%dT%H%M%S}Z_{part:03d}.jsonl"


def _corrupt_billing(envelope: JsonDict, rng: random.Random, event_id: str) -> JsonDict:
    bad = copy.deepcopy(envelope)
    bad["event_id"] = event_id
    obj = bad["data"]["object"]
    entity_type = bad["entity_type"]
    kinds = ["missing_required_field", "unknown_event_type", "bad_timestamp"]
    if entity_type == "subscription":
        kinds.append("negative_quantity")
    if "currency" in obj:
        kinds.append("unknown_currency")
    if entity_type in ("invoice", "payment", "refund"):
        kinds.append("non_integer_amount")
    if entity_type == "refund":
        kinds.append("non_positive_refund")
    kind = rng.choice(kinds)
    if kind == "missing_required_field":
        del bad["occurred_at"]
    elif kind == "unknown_event_type":
        bad["event_type"] = f"{entity_type}.archived"
    elif kind == "bad_timestamp":
        bad["occurred_at"] = bad["occurred_at"].replace("-", "/").replace("T", " ").rstrip("Z")
    elif kind == "negative_quantity":
        obj["items"][0]["quantity"] = -abs(obj["items"][0]["quantity"])
    elif kind == "unknown_currency":
        obj["currency"] = "JPY"
    elif kind == "non_integer_amount":
        field_name = "total" if entity_type == "invoice" else "amount"
        obj[field_name] = obj[field_name] + 0.5
    else:
        obj["amount"] = 0
    return bad


# ------------------------------------------------------------------------------- usage


def deliver_usage(
    events: list[UsageEvent], config: GeneratorConfig, rng: random.Random
) -> Delivery:
    """Hourly files keyed by received_at hour, delivered a few minutes after the hour closes."""
    by_hour: dict[datetime, list[UsageEvent]] = {}
    for event in events:
        by_hour.setdefault(event.received_at.replace(minute=0, second=0), []).append(event)
    files: list[LandingFile] = []
    for hour in sorted(by_hour):
        delivered_at = hour + timedelta(hours=1, seconds=rng.randint(60, 600))
        file = LandingFile("usage", f"usage_events_{hour:%Y%m%dT%H}Z_000.jsonl", delivered_at)
        file.lines = [Line(event.to_json(), event.event_id) for event in by_hour[hour]]
        files.append(file)
    delivery = Delivery(files=files)
    rates = config.anomalies
    if rates is not None:
        new_id = _IdFactory("use_", rng, {event.event_id for event in events})
        anomalies = delivery.anomalies
        _duplicate_events(files, rates.usage_duplicate_event, rng, anomalies)
        _invalid_json(files, rates.usage_invalid_json, rng, anomalies)
        _contract_violations(
            files,
            rates.usage_contract_violation,
            rng,
            anomalies,
            corrupt=_corrupt_usage,
            new_id=new_id,
        )
        _late_files(files, rates.usage_late_file, rng, anomalies)
        _redeliver_files(delivery, rates.usage_duplicate_file, rng)
    return delivery


def _corrupt_usage(record: JsonDict, rng: random.Random, event_id: str) -> JsonDict:
    bad = copy.deepcopy(record)
    bad["event_id"] = event_id
    if rng.random() < 0.5:
        del bad["customer_id"]
    else:
        bad["received_at"] = "not-a-timestamp"
    return bad


# --------------------------------------------------------------------- shared injectors


def _valid_lines(files: list[LandingFile]) -> list[tuple[int, Line]]:
    return [
        (index, line) for index, file in enumerate(files) for line in file.lines if line.event_id
    ]


def _remove_identical(lines: list[Line], target: Line) -> None:
    for position, line in enumerate(lines):
        if line is target:
            del lines[position]
            return
    raise ValueError("line not found")


def _delay_events(
    files: list[LandingFile], rate: float, rng: random.Random, out: list[AnomalyRecord]
) -> None:
    """Move single events into a file delivered 1-3 batches later (out of order across files)."""
    population = _valid_lines(files)
    for index in sorted(rng.sample(range(len(population)), sample_count(rate, len(population)))):
        file_index, line = population[index]
        target = file_index + rng.randint(1, 3)
        if target >= len(files):
            continue
        _remove_identical(files[file_index].lines, line)
        files[target].lines.append(line)
        out.append(AnomalyRecord("DELAYED_EVENT", files[target], line.event_id or ""))


def _duplicate_events(
    files: list[LandingFile], rate: float, rng: random.Random, out: list[AnomalyRecord]
) -> None:
    """At-least-once delivery: identical copies in the same file or the next one."""
    population = _valid_lines(files)
    for index in sorted(rng.sample(range(len(population)), sample_count(rate, len(population)))):
        file_index, line = population[index]
        same_file = rng.random() < 0.5 or file_index + 1 >= len(files)
        target = files[file_index if same_file else file_index + 1]
        target.lines.insert(
            rng.randint(0, len(target.lines)), Line(line.text, line.event_id, line.schema_version)
        )
        out.append(AnomalyRecord("DUPLICATE_EVENT", target, line.event_id or ""))


def _invalid_json(
    files: list[LandingFile], rate: float, rng: random.Random, out: list[AnomalyRecord]
) -> None:
    """Truncated extra copies of delivered events; the intact original is still delivered."""
    population = _valid_lines(files)
    for index in sorted(rng.sample(range(len(population)), sample_count(rate, len(population)))):
        file_index, line = population[index]
        truncated = line.text[: rng.randint(10, len(line.text) - 2)]
        target = files[file_index]
        target.lines.insert(rng.randint(0, len(target.lines)), Line(truncated, None))
        out.append(AnomalyRecord("INVALID_JSON", target, line.event_id or ""))


def _contract_violations(
    files: list[LandingFile],
    rate: float,
    rng: random.Random,
    out: list[AnomalyRecord],
    *,
    corrupt: Corruptor,
    new_id: _IdFactory,
) -> None:
    """Corrupted copies under new event ids, so quarantining them never loses business data."""
    population = _valid_lines(files)
    for index in sorted(rng.sample(range(len(population)), sample_count(rate, len(population)))):
        file_index, line = population[index]
        bad = corrupt(json.loads(line.text), rng, new_id())
        target = files[file_index]
        target.lines.insert(rng.randint(0, len(target.lines)), Line(dumps(bad), None))
        out.append(AnomalyRecord("CONTRACT_VIOLATION", target, str(bad["event_id"])))


def _shuffle_files(
    files: list[LandingFile], rate: float, rng: random.Random, out: list[AnomalyRecord]
) -> None:
    eligible = [file for file in files if len(file.lines) > 1]
    for index in sorted(rng.sample(range(len(eligible)), sample_count(rate, len(eligible)))):
        rng.shuffle(eligible[index].lines)
        out.append(AnomalyRecord("OUT_OF_ORDER_WITHIN_FILE", eligible[index]))


def _late_files(
    files: list[LandingFile], rate: float, rng: random.Random, out: list[AnomalyRecord]
) -> None:
    for index in sorted(rng.sample(range(len(files)), sample_count(rate, len(files)))):
        file = files[index]
        file.delivered_at += timedelta(days=rng.randint(1, 20), seconds=rng.randint(0, 3_600))
        out.append(AnomalyRecord("LATE_FILE", file))


def _redeliver_files(delivery: Delivery, rate: float, rng: random.Random) -> None:
    """The same object key written again later; it must be skipped by the file registry."""
    files = list(delivery.files)
    for index in sorted(rng.sample(range(len(files)), sample_count(rate, len(files)))):
        delivery.redeliveries.append(Redelivery(files[index], rng.randint(3_600, 72 * 3_600)))
        delivery.anomalies.append(AnomalyRecord("DUPLICATE_FILE", files[index]))


def _renamed_redeliveries(delivery: Delivery, rate: float, rng: random.Random) -> None:
    files = list(delivery.files)
    taken = {file.path for file in files}
    for index in sorted(rng.sample(range(len(files)), sample_count(rate, len(files)))):
        original = files[index]
        delivered_at = original.delivered_at + timedelta(seconds=rng.randint(3_600, 48 * 3_600))
        part = 0
        copy_file = LandingFile("billing", _billing_name(delivered_at, part), delivered_at)
        while copy_file.path in taken:
            part += 1
            copy_file.name = _billing_name(delivered_at, part)
        taken.add(copy_file.path)
        copy_file.lines = [
            Line(line.text, line.event_id, line.schema_version) for line in original.lines
        ]
        delivery.files.append(copy_file)
        delivery.anomalies.append(AnomalyRecord("RENAMED_REDELIVERY", copy_file))


def _record_schema_drift(delivery: Delivery) -> None:
    ordered = sorted(delivery.files, key=lambda file: (file.delivered_at, file.path))
    for file in ordered:
        if any(line.schema_version == 2 for line in file.lines):
            delivery.anomalies.append(AnomalyRecord("SCHEMA_DRIFT", file))
            return
