"""Range replacement of the daily facts is all or nothing (macro range_replace.sql).

The DuckDB tests prove the behaviour of the strategy on the local adapter. The Snowflake
branch is only rendered and parsed here; snowflake/tests/atomic_publication_test.sql checks
it against an account (docs/cloud-execution-plan.md).
"""

from __future__ import annotations

import re
from pathlib import Path

import duckdb
import pytest
from sqlfluff.core import Linter
from test_e2e_pipeline import (
    DBT_DIR,
    GOLDEN_AS_OF,
    GOLDEN_LANDING,
    REPO_ROOT,
    USAGE,
    assert_same_marts,
    build,
    full_refresh_copy,
    ingest,
    query,
)

from srp.local.errors import PipelineError
from srp.local.pipeline import run_dbt

pytestmark = [pytest.mark.e2e, pytest.mark.usefixtures("requires_dbt")]


def stored(db: Path) -> list[tuple]:
    sql = f"SELECT * EXCLUDE (probe) FROM core.{USAGE} ORDER BY date_day, customer_id"
    return query(db, sql)


def test_failed_insert_rolls_back_the_delete(tmp_path: Path) -> None:
    """The insert fails after the delete ran: readers keep every day of the last good run."""
    db = tmp_path / "w.duckdb"
    ingest(db, GOLDEN_LANDING)
    build(db, dbt_vars={"as_of_date": "2024-08-20"})
    # A NOT NULL column that the model does not supply: dbt leaves target-only columns alone,
    # so the delete succeeds and the insert of the recomputed days violates the constraint.
    conn = duckdb.connect(str(db))
    conn.execute(
        f"CREATE TABLE core.rebuilt AS SELECT *, 1 AS probe FROM core.{USAGE}; "
        f"DROP TABLE core.{USAGE}; ALTER TABLE core.rebuilt RENAME TO {USAGE}; "
        f"ALTER TABLE core.{USAGE} ALTER COLUMN probe SET NOT NULL"
    )
    conn.close()
    before = stored(db)
    replaced = query(db, f"SELECT count(*) FROM core.{USAGE} WHERE date_day >= '2024-08-17'")
    assert replaced[0][0] > 0, "nothing would be deleted, the test would prove nothing"

    with pytest.raises(PipelineError, match="TRANSFORM_FAILED"):
        build(db, dbt_vars={"as_of_date": "2024-08-20"})
    log = (DBT_DIR / "logs" / "dbt.log").read_text()
    assert "NOT NULL constraint failed" in log[-200_000:]
    assert stored(db) == before

    conn = duckdb.connect(str(db))
    conn.execute(f"ALTER TABLE core.{USAGE} DROP COLUMN probe")
    conn.close()
    build(db, dbt_vars=GOLDEN_AS_OF)
    reference = full_refresh_copy(db, tmp_path / "reference.duckdb", dbt_vars=GOLDEN_AS_OF)
    assert_same_marts(db, reference)


def rendered_snowflake_block(tmp_path: Path, arguments: str) -> str:
    completed = run_dbt(
        "compile",
        db_path=tmp_path / "empty.duckdb",
        project_dir=DBT_DIR,
        profiles_dir=DBT_DIR,
        capture=True,
        extra=[
            "--quiet",
            # An inline compile writes a directory named *.sql, which must not stay in dbt/target.
            "--target-path",
            str(tmp_path / "target"),
            "--inline",
            "{{ snowflake__range_replace_dml(" + arguments + ") }}",
        ],
    )
    return completed.stdout.strip()


def test_snowflake_block_is_one_statement_with_rollback(tmp_path: Path) -> None:
    """What dbt would send to Snowflake: a single statement that never leaves a transaction."""
    arguments = (
        "'SRP_DEV.CORE.FCT', 'SRP_DEV.CORE.FCT__TMP', '\"A\", \"B\"', 'date_day', '2024-08-20'"
    )
    sql = rendered_snowflake_block(tmp_path, arguments)
    outer = re.fullmatch(r"execute immediate \$\$\n(begin\n.*\nend;)\n\$\$", sql, re.DOTALL)
    assert outer, sql
    steps = [
        "begin transaction;",
        "delete from SRP_DEV.CORE.FCT where date_day >= cast('2024-08-20' as date);",
        'insert into SRP_DEV.CORE.FCT ("A", "B")',
        "commit;",
        "exception",
        "rollback;",
        "raise;",
    ]
    positions = [outer[1].index(step) for step in steps]
    assert positions == sorted(positions)
    # Both levels must parse: to sqlfluff the $$ body is an opaque string.
    linter = Linter(dialect="snowflake")
    for text in (sql + ";\n", outer[1] + "\n"):
        parsed = linter.parse_string(text)
        assert not parsed.violations, parsed.violations
        assert parsed.tree is not None
        assert not list(parsed.tree.recursive_crawl("unparsable"))


def test_account_test_runs_the_rendered_block(tmp_path: Path) -> None:
    """snowflake/tests/atomic_publication_test.sql must test the SQL that dbt really sends."""
    probe = "SRP_DEV.CORE.SRP_ATOMIC_PROBE"
    arguments = f"'{probe}', '{probe}_NEW', '\"DATE_DAY\", \"AMOUNT\"', 'date_day', '2025-01-02'"
    sql = rendered_snowflake_block(tmp_path, arguments)
    body = sql.removeprefix("execute immediate $$\n").removesuffix("\n$$")
    script = (REPO_ROOT / "snowflake" / "tests" / "atomic_publication_test.sql").read_text()
    assert "'\n" + body.replace("'", "''") + "\n'" in script.replace("<% env %>", "DEV")
