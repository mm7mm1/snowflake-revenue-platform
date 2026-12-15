"""CLI wiring of the local simulation commands (independent of srp.cli)."""

from __future__ import annotations

import argparse
import json

import pytest

from srp.local import SIMULATION_BANNER
from srp.local import cli as local_cli
from srp.quality import cli as quality_cli


def run(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="srp")
    subparsers = parser.add_subparsers(dest="command", required=True)
    local_cli.register(subparsers)
    quality_cli.register(subparsers)
    args = parser.parse_args(argv)
    return int(args.func(args))


def test_load_and_cdc_commands_print_banner(tmp_path, fixture_landing, capsys) -> None:
    db = tmp_path / "w.duckdb"
    assert run(["load-local", "--landing", str(fixture_landing), "--db", str(db)]) == 0
    assert run(["cdc-local", "--db", str(db)]) == 0
    assert run(["cdc-local", "--db", str(db), "--source", "billing", "--recover-stale"]) == 0
    out = capsys.readouterr().out
    assert out.count(SIMULATION_BANNER) == 3
    assert "billing_events: batch load-billing_events-" in out
    assert "read 14, inserted 7, duplicate 4, quarantined 3" in out
    assert "read 14, inserted 0, duplicate 11, quarantined 3" in out


def test_incomplete_load_exits_non_zero_unless_allowed(tmp_path, landing, capsys) -> None:
    path = "billing/events/date=2024-03-01/billing_events_20240301T100000Z_001.jsonl"
    landing.add(path, b"\xff\n", "2024-03-01T11:00:00Z")
    argv = ["load-local", "--landing", str(landing.root), "--db", str(tmp_path / "w.duckdb")]
    assert run(argv) == 1
    captured = capsys.readouterr()
    assert f"LOAD_FAILED {path}: invalid UTF-8 at byte 0" in captured.out
    assert f"failed files: billing_events:{path}" in captured.err
    assert run([*argv, "--allow-partial"]) == 0


def test_missing_landing_exits_non_zero(tmp_path, capsys) -> None:
    code = run(
        ["load-local", "--landing", str(tmp_path / "nope"), "--db", str(tmp_path / "w.duckdb")]
    )
    assert code == 1
    assert "SOURCE_MISSING" in capsys.readouterr().err


def test_replay_export_and_corrections(tmp_path, fixture_landing, capsys) -> None:
    db = tmp_path / "w.duckdb"
    run(["load-local", "--landing", str(fixture_landing), "--db", str(db)])
    run(["cdc-local", "--db", str(db)])
    export = tmp_path / "q.jsonl"
    assert (
        run(["replay-quarantine", "--db", str(db), "--source", "usage", "--export", str(export)])
        == 0
    )
    entries = [json.loads(line) for line in export.read_text().splitlines()]
    assert [e["error_code"] for e in entries] == ["INVALID_JSON"]
    entries[0]["raw_line"] = None
    export.write_text(json.dumps(entries[0]) + "\n")
    assert (
        run(
            [
                "replay-quarantine",
                "--db",
                str(db),
                "--source",
                "usage",
                "--corrections",
                str(export),
            ]
        )
        == 0
    )
    assert "replayed 0, dismissed 1" in capsys.readouterr().out


def test_reset_removes_only_duckdb_files(tmp_path, capsys) -> None:
    db = tmp_path / "w.duckdb"
    db.write_bytes(b"")
    assert run(["reset-local", "--db", str(db)]) == 0
    assert not db.exists()
    other = tmp_path / "notes.txt"
    other.write_text("keep")
    assert run(["reset-local", "--db", str(other)]) == 1
    assert other.exists()


def test_run_local_without_dbt_project(tmp_path, fixture_landing, capsys) -> None:
    db = tmp_path / "w.duckdb"
    code = run(
        [
            "run-local",
            "--landing",
            str(fixture_landing),
            "--db",
            str(db),
            "--dbt-project-dir",
            str(tmp_path / "no-dbt"),
        ]
    )
    assert code == 1
    assert "TRANSFORM_FAILED: no dbt project" in capsys.readouterr().err


@pytest.mark.parametrize("command", ["verify-local", "verify-golden"])
def test_verify_commands_fail_cleanly_without_warehouse(tmp_path, command, capsys) -> None:
    assert run([command, "--db", str(tmp_path / "missing.duckdb")]) == 1
    assert "DQ_FAILED" in capsys.readouterr().err
