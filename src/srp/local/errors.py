"""Pipeline error classes (docs/specification.md section 3.3)."""

from __future__ import annotations

from typing import Literal

ErrorClass = Literal[
    "SOURCE_MISSING", "LOAD_FAILED", "CDC_FAILED", "TRANSFORM_FAILED", "DQ_FAILED", "DEPLOY_FAILED"
]


class PipelineError(RuntimeError):
    """A pipeline step failed; the step's target tables were left untouched."""

    def __init__(self, error_class: ErrorClass, message: str) -> None:
        super().__init__(f"{error_class}: {message}")
        self.error_class: ErrorClass = error_class


class InjectedFaultError(RuntimeError):
    """Raised by the fault-injection hooks to prove that a step is atomic."""
