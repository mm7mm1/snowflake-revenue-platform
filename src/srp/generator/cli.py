"""`srp generate`: write synthetic landing files and ground truth."""

from __future__ import annotations

import argparse
import sys
import time
from datetime import date
from pathlib import Path

from srp.generator.config import PROFILES, AnomalyRates, GeneratorConfig, profile_by_name
from srp.generator.generate import generate


def register(subparsers: argparse._SubParsersAction[argparse.ArgumentParser]) -> None:
    parser = subparsers.add_parser(
        "generate",
        help="generate synthetic landing files and ground truth",
        description="Deterministic synthetic data: same seed and options, byte-identical files.",
    )
    parser.add_argument("--profile", choices=sorted(PROFILES), default="small")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--start", type=date.fromisoformat, default=date(2024, 1, 1))
    parser.add_argument("--end", type=date.fromisoformat, default=date(2025, 12, 31))
    parser.add_argument("--schema-change-date", type=date.fromisoformat, default=date(2025, 3, 1))
    parser.add_argument("--landing", type=Path, default=Path("data/landing"))
    parser.add_argument("--truth", type=Path, default=Path("data/truth"))
    parser.add_argument(
        "--clean",
        action="store_true",
        help="remove previously generated landing/truth output first (only generator-owned paths)",
    )
    parser.add_argument(
        "--no-anomalies",
        action="store_true",
        help="write anomaly-free deliveries (schema evolution and weekend FX gaps remain)",
    )
    parser.set_defaults(func=_run)


def _run(args: argparse.Namespace) -> int:
    config = GeneratorConfig(
        profile=profile_by_name(args.profile),
        seed=args.seed,
        start=args.start,
        end=args.end,
        schema_change_date=args.schema_change_date,
        anomalies=None if args.no_anomalies else AnomalyRates(),
    )
    started = time.perf_counter()
    try:
        summary = generate(config, args.landing, args.truth, clean=args.clean)
    except FileExistsError as exc:
        print(f"srp generate: {exc}", file=sys.stderr)
        return 2
    elapsed = time.perf_counter() - started
    print(
        f"synthetic data: profile={args.profile} seed={args.seed} window={args.start}..{args.end} "
        f"anomalies={'off' if args.no_anomalies else 'on'}"
    )
    print(
        f"customers={summary.customers} billing_events={summary.billing_events} "
        f"usage_events={summary.usage_events} files={summary.files} "
        f"manifest_entries={summary.manifest_entries} anomalies={summary.anomalies}"
    )
    print(f"landing={args.landing} truth={args.truth} elapsed={elapsed:.1f}s")
    return 0
