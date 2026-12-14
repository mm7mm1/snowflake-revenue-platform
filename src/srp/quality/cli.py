"""`srp verify-local` and `srp verify-golden`: marts vs independent oracles (local only)."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from srp.local import SIMULATION_BANNER
from srp.local.pipeline import default_db_path
from srp.quality.verify import VerificationError, verify_against_truth, verify_golden


def register(subparsers: argparse._SubParsersAction[argparse.ArgumentParser]) -> None:
    local = subparsers.add_parser(
        "verify-local", help="LOCAL SIMULATION: compare DuckDB marts with generator ground truth"
    )
    local.add_argument("--db", type=Path, default=None)
    local.add_argument("--truth", type=Path, default=Path("data/truth"))
    local.set_defaults(func=cmd_verify_local)

    golden = subparsers.add_parser(
        "verify-golden", help="LOCAL SIMULATION: compare DuckDB marts with tests/golden"
    )
    golden.add_argument("--db", type=Path, default=None)
    golden.add_argument("--golden", type=Path, default=Path("tests/golden"))
    golden.set_defaults(func=cmd_verify_golden)


def cmd_verify_local(args: argparse.Namespace) -> int:
    print(SIMULATION_BANNER, flush=True)
    db_path = Path(args.db) if args.db is not None else default_db_path()
    try:
        report = verify_against_truth(db_path, args.truth)
    except VerificationError as exc:
        print(f"[srp] FAILED DQ_FAILED: {exc}", file=sys.stderr)
        return 1
    print(report.render())
    return 0 if report.ok else 1


def cmd_verify_golden(args: argparse.Namespace) -> int:
    print(SIMULATION_BANNER, flush=True)
    db_path = Path(args.db) if args.db is not None else default_db_path()
    try:
        report = verify_golden(db_path, args.golden)
    except VerificationError as exc:
        print(f"[srp] FAILED DQ_FAILED: {exc}", file=sys.stderr)
        return 1
    print(report.render())
    return 0 if report.ok else 1
