"""
run_sql (the advisor's escape hatch) reads the real health database and can never change it:
SELECT/WITH only, a read-only connection with a SQLite authorizer (so ATTACH / VACUUM INTO
can't re-open the file read-write or create files), a row cap and a time limit.
"""
import sqlite3

import pytest
from sqlalchemy import text

from backend.src.advisor import sql as advisor_sql
from backend.src.advisor.sql import SqlError, check_select, connect_read_only, run_select

ROW_ID = "test-advisor-sql-row"


@pytest.fixture
def db_path(app):
    from backend.src.database import DB_PATH, engine

    with engine.begin() as conn:
        conn.execute(text("INSERT INTO sleep (id, day, score) VALUES (:id, '1999-01-01', 81)"), {"id": ROW_ID})
    yield DB_PATH
    with engine.begin() as conn:
        conn.execute(text("DELETE FROM sleep WHERE id = :id"), {"id": ROW_ID})


def _sleep_rows():
    from backend.src.database import engine

    with engine.connect() as conn:
        return [tuple(r) for r in conn.execute(text("SELECT id, score FROM sleep ORDER BY id"))]


def test_reads_the_app_database(db_path):
    result = run_select(f"SELECT id, score FROM sleep WHERE id = '{ROW_ID}'")
    assert result == {"columns": ["id", "score"], "rows": [[ROW_ID, 81]], "row_count": 1, "truncated": False}
    # The connection really points at DB_PATH.
    conn = connect_read_only(db_path)
    try:
        assert any(db_path in str(row) for row in conn.execute("PRAGMA database_list"))
    finally:
        conn.close()


@pytest.mark.parametrize(
    "statement",
    [
        "DELETE FROM sleep",
        "UPDATE sleep SET score = 0",
        "DROP TABLE sleep",
        "INSERT INTO sleep (id, day) VALUES ('x', '2026-01-02')",
        "CREATE TEMP TABLE scratch (a)",
        "PRAGMA query_only = 0",
        "VACUUM",
        "ATTACH DATABASE 'x.db' AS rw",
        "REPLACE INTO sleep (id, day) VALUES ('x', '2026-01-02')",
        "SELECT 1; DELETE FROM sleep",
        "-- comment\nDELETE FROM sleep",
        "/* SELECT */ DELETE FROM sleep",
        "WITH x AS (SELECT 1) DELETE FROM sleep",
        "WITH x AS (SELECT 1) INSERT INTO sleep (id, day) SELECT 'y', '2026-01-03'",
    ],
)
def test_cannot_modify_data(db_path, statement):
    before = _sleep_rows()
    assert (ROW_ID, 81) in before
    with pytest.raises(SqlError):
        run_select(statement)
    assert _sleep_rows() == before


def test_authorizer_blocks_attach_and_vacuum_into_at_the_connection(db_path, tmp_path):
    # Defence in depth: even if a statement got past check_select, the connection refuses it.
    conn = connect_read_only(db_path)
    try:
        with pytest.raises(sqlite3.Error):
            conn.execute(f"ATTACH DATABASE '{db_path}' AS rw")
        with pytest.raises(sqlite3.Error):
            conn.execute(f"VACUUM INTO '{tmp_path / 'copy.db'}'")
        with pytest.raises(sqlite3.Error):
            conn.execute("DELETE FROM sleep")
    finally:
        conn.close()
    assert not (tmp_path / "copy.db").exists()


def test_comments_before_select_are_fine(db_path):
    assert check_select("-- why\n/* note */ SELECT 1;") == "-- why\n/* note */ SELECT 1"
    assert run_select("  select count(*) AS n from sleep  ;")["columns"] == ["n"]


def test_rows_are_capped(db_path):
    query = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500) SELECT i FROM n"
    result = run_select(query)
    assert result["row_count"] == advisor_sql.MAX_ROWS == 200
    assert result["truncated"] is True


def test_slow_queries_are_interrupted(db_path):
    query = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT count(*) FROM n"
    with pytest.raises(SqlError, match="took longer"):
        run_select(query, timeout_s=0.2)


def test_wrong_names_come_with_a_schema_hint(db_path):
    with pytest.raises(SqlError) as err:
        run_select("SELECT nope FROM sleep")
    assert "score" in err.value.hint["columns"]["sleep"]
    with pytest.raises(SqlError) as err:
        run_select("SELECT * FROM nonexistent")
    assert "sleep_session" in err.value.hint["tables"]


def test_long_cells_are_shortened(db_path):
    result = run_select("SELECT printf('%.500c', 'x') AS long_text")
    assert len(result["rows"][0][0]) <= advisor_sql.MAX_CELL_CHARS + 1


def test_rejects_empty_and_huge_queries():
    with pytest.raises(SqlError):
        check_select("  ")
    with pytest.raises(SqlError):
        check_select("SELECT " + "1," * 3000 + "1")
    with pytest.raises(SqlError):
        check_select(None)
