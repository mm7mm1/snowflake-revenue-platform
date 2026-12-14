"""Source data contracts: loading and validation (contracts/, docs/data-contracts.md)."""

from srp.contracts.validate import (
    CONTRACT_VIOLATION,
    INVALID_JSON,
    Contracts,
    SourceReport,
    ValidationReport,
    check_json_line,
    default_contracts_dir,
    source_of,
    validate_file,
    validate_landing,
)

__all__ = [
    "CONTRACT_VIOLATION",
    "INVALID_JSON",
    "Contracts",
    "SourceReport",
    "ValidationReport",
    "check_json_line",
    "default_contracts_dir",
    "source_of",
    "validate_file",
    "validate_landing",
]
