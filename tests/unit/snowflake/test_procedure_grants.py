"""Owner's rights procedures are granted one by one, and operator procedures to nobody.

USAGE on an EXECUTE AS OWNER procedure is the right to act as SRP_<ENV>_OWNER. These checks read
the SQL files only: they prove what the migrations ask for, not what an account enforces
(snowflake/tests/permission_tests.sql does that against a real environment).
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

SNOWFLAKE = Path(__file__).resolve().parents[3] / "snowflake"
MIGRATIONS = sorted((SNOWFLAKE / "migrations").rglob("V*.sql"))

# Called by the scheduled tasks or by the backfill script, both as SRP_<ENV>_INGEST.
ROUTINE = {
    "SP_LOAD_SOURCE(VARCHAR, DATE, DATE, BOOLEAN)",
    "SP_LOAD_REFERENCE_DAILY()",
    "SP_CDC_BILLING_EVENTS()",
    "SP_CDC_PRODUCT_USAGE_EVENTS()",
    "SP_RECORD_TASK_GRAPH_RUN(VARCHAR, VARCHAR, VARCHAR, VARCHAR)",
}
# Change accepted data on a human decision: only SRP_<ENV>_OWNER.
OPERATOR = {
    "SP_RETRACT_EVENT(VARCHAR, VARCHAR, VARCHAR)",
    "SP_REPLAY_QUARANTINE(VARCHAR, BOOLEAN)",
}

CREATE = re.compile(
    r"^CREATE OR REPLACE PROCEDURE OPS\.(\w+)\((.*?)\)\s*RETURNS.*?EXECUTE AS (\w+)",
    re.MULTILINE | re.DOTALL,
)
PRIVILEGE = re.compile(
    r"^(GRANT|REVOKE) ([\w, ]+?) ON (?:(ALL|FUTURE) )?PROCEDURES? (?:IN \w+ )?(.+?)\s+"
    r"(?:TO|FROM) (DATABASE ROLE|ROLE) ([^;]+);",
    re.MULTILINE | re.DOTALL,
)


def without_comments(path: Path) -> str:
    return re.sub(r"--[^\n]*", "", path.read_text())


def created(sql: str) -> dict[str, tuple[int, str]]:
    """signature -> (position, EXECUTE AS) of every procedure a file creates in OPS."""
    found = {}
    for match in CREATE.finditer(sql):
        types = [arg.split()[1] for arg in match[2].split(",") if arg.strip()]
        found[f"{match[1]}({', '.join(types)})"] = (match.start(), match[3])
    return found


def privileges(sql: str) -> list[tuple[int, str, str, str | None, str, str]]:
    return [
        (m.start(), m[1], m[2], m[3], m[4].removeprefix("OPS."), m[6])
        for m in PRIVILEGE.finditer(sql)
    ]


def test_every_procedure_is_classified() -> None:
    """A new procedure must be reviewed as routine or operator before it can be deployed."""
    procedures = {
        s: mode for p in MIGRATIONS for s, (_, mode) in created(without_comments(p)).items()
    }
    assert set(procedures) == ROUTINE | OPERATOR
    assert set(procedures.values()) == {"OWNER"}


def test_routine_procedures_are_granted_explicitly_after_create() -> None:
    """CREATE OR REPLACE makes a new object, so the grant must follow it in the same file."""
    granted = set()
    for path in MIGRATIONS:
        sql = without_comments(path)
        positions = created(sql)
        for position, action, privilege, scope, target, role in privileges(sql):
            if action != "GRANT":
                continue
            assert scope is None, f"{path.name}: schema-wide procedure grant"
            assert (privilege, role) == ("USAGE", "SRP_<% env %>.RAW_RW"), path.name
            assert target in positions, f"{path.name}: grant on {target} away from its CREATE"
            assert position > positions[target][0]
            granted.add(target)
    assert granted == ROUTINE


def test_operator_procedures_are_revoked_from_the_ingestion_role() -> None:
    revoked = set()
    for path in MIGRATIONS:
        sql = without_comments(path)
        positions = created(sql)
        for position, action, privilege, scope, target, role in privileges(sql):
            if action == "REVOKE":
                assert (privilege, scope, role) == ("USAGE", None, "SRP_<% env %>.RAW_RW")
                assert position > positions[target][0]
                revoked.add(target)
    assert revoked == OPERATOR


def test_tasks_and_ingest_scripts_call_only_routine_procedures() -> None:
    routine = {signature.split("(")[0] for signature in ROUTINE}
    operator = {signature.split("(")[0] for signature in OPERATOR}
    tasks = without_comments(next(p for p in MIGRATIONS if p.name.startswith("V013")))
    assert set(re.findall(r"CALL OPS\.(\w+)", tasks)) == routine
    for path in sorted((SNOWFLAKE / "operations").glob("*.sql")):
        sql = without_comments(path)
        called = set(re.findall(r"CALL OPS\.(\w+)", sql))
        roles = set(re.findall(r"USE ROLE SRP_<% env %>_(\w+);", sql))
        if called & operator:
            assert roles == {"OWNER"}, path.name
        if "INGEST" in roles:
            assert called <= routine, path.name


@pytest.mark.parametrize("file", ["permission_tests.sql", "infrastructure_validation.sql"])
def test_account_checks_cover_every_procedure(file: str) -> None:
    """The checks that run against an account name the same signatures."""
    sql = (SNOWFLAKE / "tests" / file).read_text()
    for signature in ROUTINE | OPERATOR:
        assert signature in sql, signature
    if file == "permission_tests.sql":
        for role in ("ingest", "engineer", "transformer", "analyst"):
            for name in ("calls_retraction", "calls_replay"):
                assert f"('{role}_{name}', 'DENIED', 'CALL " in sql
