"""Session fixtures: generated datasets (tiny on disk, small in memory) and the golden oracle."""

from __future__ import annotations

import csv
import importlib.util
import json
import sys
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType
from typing import Any

import pytest

from srp.contracts import Contracts
from srp.generator.config import PROFILES, GeneratorConfig
from srp.generator.generate import generate
from srp.generator.simulator import SimulationResult, simulate

REPO_ROOT = Path(__file__).resolve().parents[3]
ORACLE_PATH = REPO_ROOT / "tests" / "golden" / "mrr_oracle.py"


def load_oracle() -> ModuleType:
    name = "srp_golden_mrr_oracle"
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, ORACLE_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


@dataclass(frozen=True)
class Run:
    config: GeneratorConfig
    landing: Path
    truth: Path

    def manifest(self) -> list[dict[str, Any]]:
        text = (self.landing / "_manifests" / "deliveries.jsonl").read_text(encoding="utf-8")
        return [json.loads(line) for line in text.splitlines()]

    def truth_rows(self, name: str) -> list[dict[str, str]]:
        with (self.truth / name).open(encoding="utf-8", newline="") as handle:
            return list(csv.DictReader(handle))

    def lines(self, source_prefix: str) -> list[tuple[str, str]]:
        """(relative path, line) for every line of every file under a source prefix."""
        result = []
        for path in sorted((self.landing / source_prefix).rglob("*.jsonl")):
            relative = path.relative_to(self.landing).as_posix()
            result.extend(
                (relative, line) for line in path.read_text(encoding="utf-8").splitlines()
            )
        return result


def _generate(root: Path, config: GeneratorConfig) -> Run:
    run = Run(config, root / "landing", root / "truth")
    generate(config, run.landing, run.truth)
    return run


@pytest.fixture(scope="session")
def oracle() -> ModuleType:
    return load_oracle()


@pytest.fixture(scope="session")
def contracts() -> Contracts:
    return Contracts()


@pytest.fixture(scope="session")
def tiny_run(tmp_path_factory: pytest.TempPathFactory) -> Run:
    return _generate(tmp_path_factory.mktemp("tiny"), GeneratorConfig(PROFILES["tiny"]))


@pytest.fixture(scope="session")
def tiny_clean_run(tmp_path_factory: pytest.TempPathFactory) -> Run:
    config = GeneratorConfig(PROFILES["tiny"], anomalies=None)
    return _generate(tmp_path_factory.mktemp("tiny_clean"), config)


@pytest.fixture(scope="session")
def small_run(tmp_path_factory: pytest.TempPathFactory) -> Run:
    return _generate(tmp_path_factory.mktemp("small"), GeneratorConfig(PROFILES["small"]))


@pytest.fixture(scope="session")
def small_sim() -> SimulationResult:
    return simulate(GeneratorConfig(PROFILES["small"]))


@pytest.fixture(scope="session")
def small_envelopes(small_sim: SimulationResult) -> list[dict[str, Any]]:
    """The clean event stream (before delivery anomalies) as JSON envelopes."""
    return [event.to_envelope() for event in small_sim.events]
