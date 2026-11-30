"""
The advisor must read the real health database and must not be able to change it.
No Ollama server is contacted: ChatOllama only builds HTTP clients on construction.
"""

import httpx
import pytest
from sqlalchemy import text

# A row of our own (the test database is shared with other test modules).
ROW_ID = "test-llm-row"
ROW = (ROW_ID, 81)


@pytest.fixture
def seeded_db():
    from backend.src.database import DB_PATH, engine, init_db

    init_db()
    with engine.begin() as conn:
        conn.execute(
            text("INSERT INTO sleep (id, day, score) VALUES (:id, '1999-01-01', 81)"),
            {"id": ROW_ID},
        )
    yield DB_PATH
    with engine.begin() as conn:
        conn.execute(text("DELETE FROM sleep WHERE id = :id"), {"id": ROW_ID})


@pytest.fixture
def analyst(seeded_db, monkeypatch):
    def no_network(*args, **kwargs):
        raise AssertionError("DataAnalyst must not contact Ollama on construction")

    monkeypatch.setattr(httpx.Client, "send", no_network)
    monkeypatch.setattr(httpx.AsyncClient, "send", no_network)

    from backend.src.llm import DataAnalyst

    return DataAnalyst()


def _sleep_rows():
    from backend.src.database import engine

    with engine.connect() as conn:
        rows = conn.execute(text("SELECT id, score FROM sleep ORDER BY id"))
        return [tuple(row) for row in rows]


def test_analyst_uses_the_app_database(analyst, seeded_db):
    assert analyst.db_path == seeded_db
    # The open connection really points at DB_PATH (not backend/oura_database.db).
    assert seeded_db in analyst.db.run("PRAGMA database_list")
    query = f"SELECT id, score FROM sleep WHERE id = '{ROW_ID}'"
    assert analyst.db.run(query) == str([ROW])
    assert "sleep" in analyst.db.get_usable_table_names()
    assert "CREATE TABLE sleep" in analyst.db.get_table_info(["sleep"])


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
    ],
)
def test_analyst_cannot_modify_data(analyst, statement):
    before = _sleep_rows()
    assert ROW in before
    with pytest.raises(Exception):
        analyst.db.run(statement)
    assert _sleep_rows() == before


def test_attach_cannot_bypass_read_only(analyst, seeded_db, tmp_path):
    before = _sleep_rows()
    # mode=ro alone would let ATTACH re-open the same file read-write.
    with pytest.raises(Exception):
        analyst.db.run(f"ATTACH DATABASE '{seeded_db}' AS rw")
    with pytest.raises(Exception):
        analyst.db.run(f"VACUUM INTO '{tmp_path / 'copy.db'}'")
    assert not (tmp_path / "copy.db").exists()
    assert _sleep_rows() == before


def test_agent_tool_errors_instead_of_writing(analyst):
    # This is the call path the LLM's sql_db_query tool uses.
    before = _sleep_rows()
    result = analyst.db.run_no_throw("DELETE FROM sleep")
    assert result.startswith("Error")
    assert _sleep_rows() == before


def test_llm_has_no_stdout_callbacks(analyst):
    assert not analyst.llm.callbacks


def test_chat_runs_agent_quietly(analyst, monkeypatch):
    captured = {}

    class FakeExecutor:
        def invoke(self, inputs, **kwargs):
            return {"output": "Your sleep score was 81.", "intermediate_steps": []}

    def fake_create_sql_agent(**kwargs):
        captured.update(kwargs)
        return FakeExecutor()

    from backend.src import llm

    monkeypatch.setattr(llm, "create_sql_agent", fake_create_sql_agent)
    reply = analyst.chat([{"role": "user", "content": "How did I sleep?"}])

    assert reply == {"response": "Your sleep score was 81.", "thoughts": []}
    assert captured["verbose"] is False
    assert captured["db"] is analyst.db
