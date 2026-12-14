"""`srp` subcommands for the local simulation: load-local, cdc-local, run-local,
replay-quarantine, retract-event, reset-local. Every command states that it is a local
simulation."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from srp.local import SIMULATION_BANNER
from srp.local.cdc import (
    CDC_SOURCES,
    export_quarantine,
    read_corrections,
    recover_stale_stream,
    replay_quarantine,
    resolve_cdc_source,
    retract_event,
    run_cdc,
)
from srp.local.db import connect
from srp.local.errors import PipelineError
from srp.local.loader import LoadResult, load_landing
from srp.local.manifest import MANIFEST_RELATIVE_PATH, parse_utc, resolve_source
from srp.local.pipeline import default_db_path, run_dbt, run_generator


def register(subparsers: argparse._SubParsersAction[argparse.ArgumentParser]) -> None:
    load = subparsers.add_parser(
        "load-local", help="LOCAL SIMULATION of COPY INTO RAW (DuckDB, no Snowflake)"
    )
    _add_db(load)
    _add_landing(load)
    load.add_argument("--until", type=parse_utc, help="only deliveries up to this ISO timestamp")
    load.add_argument("--force", action="store_true", help="ignore the file registry (FORCE)")
    load.add_argument(
        "--source", action="append", choices=["billing", "usage", "crm", "fx"], help="repeatable"
    )
    _add_allow_partial(load)
    load.set_defaults(func=cmd_load)

    cdc = subparsers.add_parser("cdc-local", help="LOCAL SIMULATION of stream + task CDC")
    _add_db(cdc)
    cdc.add_argument("--source", choices=["billing", "usage", "all"], default="all")
    cdc.add_argument(
        "--recover-stale",
        action="store_true",
        help="reprocess RAW from offset 0 (stale-stream recovery; idempotent)",
    )
    cdc.set_defaults(func=cmd_cdc)

    run = subparsers.add_parser(
        "run-local", help="LOCAL SIMULATION: generate -> load -> CDC -> dbt build -> verify"
    )
    _add_db(run)
    _add_landing(run)
    run.add_argument("--truth", type=Path, default=Path("data/truth"))
    run.add_argument("--profile", default="small")
    run.add_argument("--seed", type=int, default=None)
    run.add_argument("--regenerate", action="store_true", help="regenerate even if landing exists")
    run.add_argument("--until", type=parse_utc, help="load deliveries up to this ISO timestamp")
    run.add_argument("--full-refresh", action="store_true", help="dbt build --full-refresh")
    run.add_argument("--skip-dbt", action="store_true")
    run.add_argument("--skip-verify", action="store_true")
    run.add_argument("--dbt-project-dir", type=Path, default=Path("dbt"))
    run.add_argument("--dbt-profiles-dir", type=Path, default=Path("dbt"))
    run.add_argument("--dbt-target", default="local")
    _add_allow_partial(run)
    run.set_defaults(func=cmd_run)

    replay = subparsers.add_parser(
        "replay-quarantine", help="LOCAL SIMULATION: export or replay quarantined rows"
    )
    _add_db(replay)
    replay.add_argument("--source", choices=["billing", "usage"], required=True)
    mode = replay.add_mutually_exclusive_group(required=True)
    mode.add_argument("--export", type=Path, help="write unresolved rows as JSONL")
    mode.add_argument(
        "--corrections", type=Path, help="JSONL from --export with corrected raw_line values"
    )
    replay.add_argument("--no-cdc", action="store_true", help="do not run CDC after replay")
    replay.set_defaults(func=cmd_replay)

    retract = subparsers.add_parser(
        "retract-event",
        help="LOCAL SIMULATION of OPS.SP_RETRACT_EVENT: move a CLEAN event to quarantine",
    )
    _add_db(retract)
    retract.add_argument("--source", choices=["billing", "usage"], required=True)
    retract.add_argument("--event-id", required=True)
    retract.add_argument("--reason", required=True, help="why the event is wrong")
    retract.add_argument("--retracted-by", default="local-operator", help="operator or ticket")
    retract.set_defaults(func=cmd_retract)

    reset = subparsers.add_parser("reset-local", help="LOCAL SIMULATION: delete the DuckDB file")
    _add_db(reset)
    reset.set_defaults(func=cmd_reset)


def _add_db(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--db",
        type=Path,
        default=None,
        help="DuckDB file (default: $SRP_DUCKDB_PATH or data/local/warehouse.duckdb)",
    )


def _add_allow_partial(parser: argparse.ArgumentParser) -> None:
    parser.add_argument(
        "--allow-partial",
        action="store_true",
        help="exit 0 (and, for run-local, continue to dbt) when a load batch is PARTIAL",
    )


def _add_landing(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--landing", type=Path, default=Path("data/landing"))


def _db(args: argparse.Namespace) -> Path:
    return Path(args.db) if args.db is not None else default_db_path()


def _banner() -> None:
    print(SIMULATION_BANNER, flush=True)


def _fail(exc: PipelineError) -> int:
    print(f"[srp] FAILED {exc}", file=sys.stderr)
    return 1


def _print_load(result: LoadResult) -> None:
    if not result.from_manifest:
        print(f"[srp] no {MANIFEST_RELATIVE_PATH}; loaded a sorted directory listing instead")
    for batch in result.batches:
        print(f"[srp] load {batch.summary()}")
        for f in batch.files:
            if f.status == "LOAD_FAILED":
                print(f"[srp]   LOAD_FAILED {f.path}: {f.first_error}")
    if result.ignored_paths:
        print(f"[srp] ignored {len(result.ignored_paths)} manifest entries outside known sources")


def _incomplete_load(result: LoadResult, allow_partial: bool) -> PipelineError | None:
    """A PARTIAL or FAILED batch means marts would be built without some delivered data."""
    if allow_partial or not result.has_failures:
        return None
    failed = [
        f"{batch.source}:{f.path}"
        for batch in result.batches
        if batch.status in ("PARTIAL", "FAILED")
        for f in batch.files
        if f.status == "LOAD_FAILED"
    ]
    statuses = ", ".join(
        f"{b.source} {b.status}" for b in result.batches if b.status != "SUCCEEDED"
    )
    return PipelineError(
        "LOAD_FAILED",
        f"incomplete load ({statuses}); failed files: {', '.join(failed) or 'none listed'}. "
        "Fix or restore them, or rerun with --allow-partial to accept the gap.",
    )


def cmd_load(args: argparse.Namespace) -> int:
    _banner()
    sources = [resolve_source(s) for s in args.source] if args.source else None
    conn = connect(_db(args))
    try:
        result = load_landing(
            conn, args.landing, until=args.until, force=args.force, sources=sources
        )
    except PipelineError as exc:
        return _fail(exc)
    finally:
        conn.close()
    _print_load(result)
    incomplete = _incomplete_load(result, args.allow_partial)
    return _fail(incomplete) if incomplete is not None else 0


def cmd_cdc(args: argparse.Namespace) -> int:
    _banner()
    specs = CDC_SOURCES if args.source == "all" else (resolve_cdc_source(args.source),)
    conn = connect(_db(args))
    try:
        for spec in specs:
            result = recover_stale_stream(conn, spec) if args.recover_stale else run_cdc(conn, spec)
            print(f"[srp] cdc {result.summary()}")
    except PipelineError as exc:
        return _fail(exc)
    finally:
        conn.close()
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    _banner()
    db_path = _db(args)
    try:
        manifest = args.landing / MANIFEST_RELATIVE_PATH
        if args.regenerate or not manifest.is_file():
            print(f"[srp] generating profile {args.profile} into {args.landing} and {args.truth}")
            run_generator(
                profile=args.profile,
                seed=args.seed,
                landing=args.landing,
                truth=args.truth,
                extra=["--clean"] if args.regenerate else [],
            )
            # A warehouse built from a previous landing zone would mix two datasets.
            removed = _remove_warehouse(db_path)
            if removed:
                print(f"[srp] removed stale warehouse {', '.join(map(str, removed))}")
        conn = connect(db_path)
        try:
            loaded = load_landing(conn, args.landing, until=args.until)
            _print_load(loaded)
            # CDC still runs so the delivered rows are not stranded in RAW; dbt does not.
            for spec in CDC_SOURCES:
                print(f"[srp] cdc {run_cdc(conn, spec).summary()}")
        finally:
            # dbt opens the same file; DuckDB allows one writing process.
            conn.close()
        incomplete = _incomplete_load(loaded, args.allow_partial)
        if incomplete is not None:
            raise incomplete
        if args.skip_dbt:
            return 0
        run_dbt(
            "build",
            db_path=db_path,
            project_dir=args.dbt_project_dir,
            profiles_dir=args.dbt_profiles_dir,
            target=args.dbt_target,
            full_refresh=args.full_refresh,
        )
    except PipelineError as exc:
        return _fail(exc)
    if args.skip_verify:
        return 0
    if args.until is not None:
        print("[srp] verify skipped: ground truth covers the full window, --until was given")
        return 0
    from srp.quality.verify import verify_against_truth  # noqa: PLC0415 - avoid import cycle

    report = verify_against_truth(db_path, args.truth)
    print(report.render())
    return 0 if report.ok else 1


def cmd_replay(args: argparse.Namespace) -> int:
    _banner()
    spec = resolve_cdc_source(args.source)
    conn = connect(_db(args))
    try:
        if args.export is not None:
            count = export_quarantine(conn, spec, args.export)
            print(f"[srp] exported {count} unresolved {spec.name} quarantine rows to {args.export}")
            return 0
        result = replay_quarantine(conn, spec, read_corrections(args.corrections))
        print(f"[srp] {result.summary()}")
        if not args.no_cdc and result.replayed:
            print(f"[srp] cdc {run_cdc(conn, spec).summary()}")
    except PipelineError as exc:
        return _fail(exc)
    finally:
        conn.close()
    return 0


def cmd_retract(args: argparse.Namespace) -> int:
    _banner()
    conn = connect(_db(args))
    try:
        result = retract_event(
            conn,
            resolve_cdc_source(args.source),
            args.event_id,
            reason=args.reason,
            retracted_by=args.retracted_by,
        )
    except ValueError as exc:
        print(f"[srp] FAILED {exc}", file=sys.stderr)
        return 1
    finally:
        conn.close()
    print(f"[srp] {result.summary()}")
    return 0


def cmd_reset(args: argparse.Namespace) -> int:
    _banner()
    db_path = _db(args)
    if db_path.suffix != ".duckdb":
        print(f"[srp] refusing to delete {db_path}: not a .duckdb file", file=sys.stderr)
        return 1
    removed = _remove_warehouse(db_path)
    print(f"[srp] removed {', '.join(map(str, removed)) or 'nothing'}")
    return 0


def _remove_warehouse(db_path: Path) -> list[Path]:
    removed = [p for p in (db_path, db_path.with_name(db_path.name + ".wal")) if p.exists()]
    for path in removed:
        path.unlink()
    return removed
