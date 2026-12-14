"""`srp` entry point, `srp generate`, `srp validate-contracts` and the committed sample."""

from __future__ import annotations

import hashlib
from pathlib import Path

import pytest

from srp import cli

REPO_ROOT = Path(__file__).resolve().parents[3]
SAMPLES = REPO_ROOT / "data" / "samples"
# Keep in sync with docs/synthetic-data.md ("Regenerating the committed sample").
SAMPLE_ARGS = ["--profile", "tiny", "--seed", "42", "--start", "2025-01-01", "--end", "2025-08-31"]


def hashes(root: Path) -> dict[str, str]:
    return {
        path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def test_generate_and_validate_through_the_cli(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    landing, truth = tmp_path / "landing", tmp_path / "truth"
    args = ["generate", *SAMPLE_ARGS, "--landing", str(landing), "--truth", str(truth)]
    assert cli.main(args) == 0
    assert "synthetic data: profile=tiny" in capsys.readouterr().out
    assert cli.main(args) == 2
    assert "--clean" in capsys.readouterr().err
    assert cli.main([*args, "--clean"]) == 0
    assert cli.main(["validate-contracts", "--landing", str(landing)]) == 0
    assert cli.main(["validate-contracts", "--landing", str(landing), "--fail-on-invalid"]) == 1
    capsys.readouterr()
    one_file = next((landing / "fx").rglob("*.csv"))
    assert cli.main(["validate-contracts", "--file", str(one_file), "--json"]) == 0
    assert '"fx"' in capsys.readouterr().out


def test_no_anomalies_flag_gives_a_fully_valid_landing(tmp_path: Path) -> None:
    landing = tmp_path / "landing"
    args = ["generate", *SAMPLE_ARGS, "--no-anomalies", "--landing", str(landing)]
    assert cli.main([*args, "--truth", str(tmp_path / "truth")]) == 0
    assert cli.main(["validate-contracts", "--landing", str(landing), "--fail-on-invalid"]) == 0


def test_missing_subcommand_modules_are_skipped(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(cli, "SUBCOMMAND_MODULES", ("srp.generator.cli", "srp.does_not_exist.cli"))
    parser = cli.build_parser()
    assert "generate" in parser.format_help()


def test_no_command_prints_help(capsys: pytest.CaptureFixture[str]) -> None:
    assert cli.main([]) == 2
    assert "<command>" in capsys.readouterr().out


def test_committed_sample_matches_the_generator(tmp_path: Path) -> None:
    if not (SAMPLES / "landing").is_dir():
        pytest.skip("data/samples has not been generated")
    landing, truth = tmp_path / "landing", tmp_path / "truth"
    assert (
        cli.main(["generate", *SAMPLE_ARGS, "--landing", str(landing), "--truth", str(truth)]) == 0
    )
    assert hashes(landing) == hashes(SAMPLES / "landing")
    assert hashes(truth) == hashes(SAMPLES / "truth")
