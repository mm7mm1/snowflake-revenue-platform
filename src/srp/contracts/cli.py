"""`srp validate-contracts`: count valid and invalid records per source and reason."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from srp.contracts.validate import (
    Contracts,
    ValidationReport,
    default_contracts_dir,
    source_of,
    validate_file,
    validate_landing,
)


def register(subparsers: argparse._SubParsersAction[argparse.ArgumentParser]) -> None:
    parser = subparsers.add_parser(
        "validate-contracts",
        help="validate landing files against the source data contracts",
        description=(
            "Invalid records are expected in generated data (injected anomalies); use "
            "--fail-on-invalid to turn them into a non-zero exit code."
        ),
    )
    parser.add_argument("--landing", type=Path, default=Path("data/landing"))
    parser.add_argument("--file", type=Path, help="validate one file instead of a landing tree")
    parser.add_argument(
        "--source",
        choices=["billing", "usage", "crm", "fx"],
        help="source of --file (default: inferred from its path)",
    )
    parser.add_argument("--contracts", type=Path, default=None, help="contracts directory")
    parser.add_argument("--json", action="store_true", help="print the report as JSON")
    parser.add_argument("--fail-on-invalid", action="store_true")
    parser.set_defaults(func=_run)


def _run(args: argparse.Namespace) -> int:
    contracts = Contracts(args.contracts or default_contracts_dir())
    if args.file is not None:
        source = args.source or _infer_source(args.file)
        if source is None:
            print(f"cannot infer the source of {args.file}; pass --source")
            return 2
        report = ValidationReport({source: validate_file(contracts, args.file, source)})
    else:
        report = validate_landing(args.landing, contracts)
    print(json.dumps(report.to_dict(), indent=2) if args.json else report.render())
    return 1 if args.fail_on_invalid and report.invalid_total else 0


def _infer_source(path: Path) -> str | None:
    posix = path.as_posix()
    for marker in ("billing/events/", "product/usage/", "crm/accounts/", "fx/rates/"):
        index = posix.find(marker)
        if index >= 0:
            return source_of(posix[index:])
    return None
