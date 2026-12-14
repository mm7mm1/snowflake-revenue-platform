"""Same seed and profile give byte-identical files; named RNG streams are independent."""

from __future__ import annotations

import hashlib
from pathlib import Path

import pytest

from srp.generator.config import PROFILES, GeneratorConfig
from srp.generator.generate import generate


def tree_hashes(root: Path) -> dict[str, str]:
    return {
        path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def run(root: Path, config: GeneratorConfig) -> dict[str, str]:
    generate(config, root / "landing", root / "truth")
    return tree_hashes(root)


def test_same_seed_and_profile_are_byte_identical(tmp_path: Path) -> None:
    config = GeneratorConfig(PROFILES["tiny"], seed=7)
    first = run(tmp_path / "a", config)
    second = run(tmp_path / "b", config)
    assert len(first) > 100
    assert first == second


def test_a_different_seed_changes_the_data(tmp_path: Path) -> None:
    first = run(tmp_path / "a", GeneratorConfig(PROFILES["tiny"], seed=1))
    second = run(tmp_path / "b", GeneratorConfig(PROFILES["tiny"], seed=2))
    assert first["truth/customer_month_end_mrr.csv"] != second["truth/customer_month_end_mrr.csv"]


def test_anomaly_injection_does_not_change_business_truth(tmp_path: Path) -> None:
    with_anomalies = run(tmp_path / "a", GeneratorConfig(PROFILES["tiny"]))
    without = run(tmp_path / "b", GeneratorConfig(PROFILES["tiny"], anomalies=None))
    for name in ("customer_month_end_mrr.csv", "monthly_cash.csv", "payment_attempts_monthly.csv"):
        assert with_anomalies[f"truth/{name}"] == without[f"truth/{name}"], name
    assert with_anomalies["truth/anomalies.csv"] != without["truth/anomalies.csv"]


def test_existing_output_is_not_mixed_without_clean(tmp_path: Path) -> None:
    config = GeneratorConfig(PROFILES["tiny"])
    generate(config, tmp_path / "landing", tmp_path / "truth")
    with pytest.raises(FileExistsError):
        generate(config, tmp_path / "landing", tmp_path / "truth")
    unrelated = tmp_path / "landing" / "keep.txt"
    unrelated.write_text("not generated", encoding="utf-8")
    generate(config, tmp_path / "landing", tmp_path / "truth", clean=True)
    assert unrelated.read_text(encoding="utf-8") == "not generated"
