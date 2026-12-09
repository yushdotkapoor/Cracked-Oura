"""
Gaps in the tests of schema migrations (backend/src/migrations.py): a literal server default is written
exactly as the model spells it, including leading and trailing whitespace.
"""
from sqlalchemy import Column, String

from backend.src import migrations
from backend.src.migrations import run_migrations

from test_migrations import _alter_statements, _engine, _rows, _thing_database, _use_models

# Literal defaults whose whitespace is part of the value.
SPACED = {
    "lead": " 0", "trail": "0 ", "both": "  a b  ", "blank": " ", "blanks": "   ", "tab": "\t", "newline": "\n",
    "line": "x\n", "crlf": "a\r\n", "nbsp": " x ",
}


def test_whitespace_in_a_literal_default_is_kept(tmp_path, monkeypatch):
    engine = _thing_database(tmp_path / "spaced.db")
    _use_models(monkeypatch, *(Column(name, String, nullable=False, server_default=value)
                               for name, value in SPACED.items()))
    result = {}

    statements = _alter_statements(engine, lambda: result.update(run_migrations(engine)))

    assert result["errors"] == []
    assert result["added_columns"] == [f"thing.{name}" for name in SPACED]
    assert statements[0] == "ALTER TABLE thing ADD COLUMN lead VARCHAR NOT NULL DEFAULT ' 0'"
    assert statements[2] == "ALTER TABLE thing ADD COLUMN both VARCHAR NOT NULL DEFAULT '  a b  '"
    names = list(SPACED)
    # The existing rows, and a row inserted later, hold each default exactly.
    with engine.begin() as conn:
        conn.exec_driver_sql("INSERT INTO thing (id) VALUES (3)")
    for row in _rows(engine, f"SELECT {', '.join(names)} FROM thing ORDER BY id"):
        assert dict(zip(names, row)) == SPACED
    # The upgraded table is declared as create_all declares a fresh one.
    fresh = _engine(tmp_path / "fresh.db")
    migrations.Base.metadata.create_all(fresh)
    assert _rows(engine, "PRAGMA table_info(thing)") == _rows(fresh, "PRAGMA table_info(thing)")
