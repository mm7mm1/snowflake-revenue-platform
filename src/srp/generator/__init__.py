"""Deterministic synthetic data generator (docs/specification.md sections 2, 6 and 9)."""

from srp.generator.config import PLANNING_RATES_TO_USD, PROFILES, GeneratorConfig
from srp.generator.generate import GenerationSummary, generate

__all__ = ["PLANNING_RATES_TO_USD", "PROFILES", "GenerationSummary", "GeneratorConfig", "generate"]
