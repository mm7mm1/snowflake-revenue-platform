"""Orchestration helpers for the local pipeline: generator, dbt subprocess, defaults."""

from __future__ import annotations

import argparse
import importlib
import json
import os
import shutil
import subprocess
import sys
from collections.abc import Mapping, Sequence
from pathlib import Path

from srp.local.db import DEFAULT_DB_PATH
from srp.local.errors import PipelineError

DUCKDB_PATH_ENV = "SRP_DUCKDB_PATH"


def default_db_path() -> Path:
    return Path(os.environ.get(DUCKDB_PATH_ENV) or DEFAULT_DB_PATH)


def run_generator(
    *, profile: str, seed: int | None, landing: Path, truth: Path, extra: Sequence[str] = ()
) -> None:
    """Call `srp generate` through the generator's own argparse registration."""
    try:
        generator_cli = importlib.import_module("srp.generator.cli")
    except ImportError as exc:
        raise PipelineError(
            "SOURCE_MISSING", f"landing {landing} is missing and srp.generator is unavailable"
        ) from exc
    parser = argparse.ArgumentParser(prog="srp")
    generator_cli.register(parser.add_subparsers(dest="command"))
    argv = ["generate", "--profile", profile, "--landing", str(landing), "--truth", str(truth)]
    if seed is not None:
        argv += ["--seed", str(seed)]
    args = parser.parse_args([*argv, *extra])
    code = int(args.func(args))
    if code != 0:
        raise PipelineError("SOURCE_MISSING", f"srp generate exited with {code}")


def dbt_executable() -> str:
    candidate = Path(sys.executable).with_name("dbt")
    if candidate.is_file():
        return str(candidate)
    found = shutil.which("dbt")
    if found is None:
        raise PipelineError(
            "TRANSFORM_FAILED", "dbt executable not found; run uv sync --extra local"
        )
    return found


def run_dbt(
    command: str,
    *,
    db_path: Path,
    project_dir: Path = Path("dbt"),
    profiles_dir: Path = Path("dbt"),
    target: str = "local",
    full_refresh: bool = False,
    dbt_vars: Mapping[str, object] | None = None,
    extra: Sequence[str] = (),
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    """Run a dbt command against the local DuckDB file; raise TRANSFORM_FAILED on failure."""
    if not (project_dir / "dbt_project.yml").is_file():
        raise PipelineError("TRANSFORM_FAILED", f"no dbt project at {project_dir}")
    argv = [
        dbt_executable(),
        command,
        "--target",
        target,
        "--project-dir",
        str(project_dir),
        "--profiles-dir",
        str(profiles_dir),
    ]
    if full_refresh:
        argv.append("--full-refresh")
    if dbt_vars:
        argv += ["--vars", json.dumps(dict(dbt_vars))]
    argv += list(extra)
    env = {**os.environ, DUCKDB_PATH_ENV: str(db_path.resolve())}
    completed = subprocess.run(  # noqa: S603 - argv is built from fixed values
        argv, env=env, check=False, text=True, capture_output=capture
    )
    if completed.returncode != 0:
        tail = "\n".join((completed.stdout or "").splitlines()[-15:]) if capture else ""
        raise PipelineError(
            "TRANSFORM_FAILED", f"dbt {command} exited with {completed.returncode}\n{tail}".strip()
        )
    return completed
