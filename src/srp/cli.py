"""`srp` command line entry point.

Subcommand modules register themselves through `register(subparsers)`; each subparser sets
`func`, a callable taking the parsed namespace and returning an exit code. A module whose
optional dependencies are not installed is skipped so that the generator works without the
`local` extra.
"""

from __future__ import annotations

import argparse
import importlib
import sys
from collections.abc import Sequence
from typing import Final

SUBCOMMAND_MODULES: Final = (
    "srp.generator.cli",
    "srp.contracts.cli",
    "srp.local.cli",
    "srp.quality.cli",
)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="srp", description="Snowflake revenue platform tooling (local, no credentials)."
    )
    subparsers = parser.add_subparsers(dest="command", metavar="<command>")
    for module_name in SUBCOMMAND_MODULES:
        try:
            module = importlib.import_module(module_name)
        except ImportError as exc:
            if exc.name != module_name:
                # The module exists but a dependency is missing: say so instead of hiding it.
                print(f"srp: skipping {module_name}: {exc}", file=sys.stderr)
            continue
        module.register(subparsers)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    handler = getattr(args, "func", None)
    if handler is None:
        parser.print_help()
        return 2
    result = handler(args)
    return 0 if result is None else int(result)


if __name__ == "__main__":
    raise SystemExit(main())
