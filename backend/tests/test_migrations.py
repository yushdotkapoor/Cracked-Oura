"""Schema migrations: older databases gain the new columns and indexes, data stays intact."""
import hashlib
import os
import subprocess
import types
from datetime import date
from pathlib import Path

import pytest
from sqlalchemy import (
    JSON, Column, Computed, FetchedValue, Integer, MetaData, String, Table, create_engine, event, func, inspect, text,
)
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from backend.src import migrations
from backend.src.migrations import SCHEMA_VERSION, get_schema_version, run_migrations
from backend.src.models import Base, SleepSession

REPO_ROOT = Path(__file__).resolve().parents[2]


def _engine(path):
    return create_engine(f"sqlite:///{path}")


def _columns(engine, table):
    return {c["name"] for c in inspect(engine).get_columns(table)}


def _indexes(engine, table):
    return {ix["name"] for ix in inspect(engine).get_indexes(table)}


def _older_schema(path):
    """A database as an older version made it: fewer tables, columns and indexes, with rows."""
    engine = _engine(path)
    with engine.begin() as conn:
        conn.execute(text("CREATE TABLE sleep (id VARCHAR NOT NULL PRIMARY KEY, day DATE NOT NULL, score INTEGER, "
                          "contributors JSON)"))
        conn.execute(text("CREATE TABLE sleep_session (id VARCHAR NOT NULL PRIMARY KEY, day DATE NOT NULL, "
                          "start_time DATETIME, end_time DATETIME, type VARCHAR, total_sleep_duration INTEGER, "
                          "average_hrv INTEGER)"))
        conn.execute(text("CREATE TABLE tag (id VARCHAR NOT NULL PRIMARY KEY, start_time DATETIME, "
                          "tag_type_code VARCHAR)"))
        conn.execute(text("INSERT INTO sleep VALUES ('s1', '2026-01-02', 80, '{\"deep_sleep\": 70}'), "
                          "('s2', '2026-01-03', 75, NULL)"))
        conn.execute(text("INSERT INTO sleep_session VALUES ('n1', '2026-01-02', '2026-01-01 23:00:00.000000', "
                          "'2026-01-02 07:00:00.000000', 'long_sleep', 27000, 51)"))
        conn.execute(text("INSERT INTO tag VALUES ('t1', '2026-01-01 20:00:00.000000', 'tag_generic_alcohol')"))
    return engine


def _rows(engine, sql):
    with engine.connect() as conn:
        return [tuple(r) for r in conn.execute(text(sql))]


def test_older_schema_is_brought_up_to_date(tmp_path, monkeypatch):
    engine = _older_schema(tmp_path / "old.db")
    before_sleep = _rows(engine, "SELECT id, day, score, contributors FROM sleep ORDER BY id")
    before_session = _rows(engine, "SELECT * FROM sleep_session")

    result = run_migrations(engine)

    assert result["errors"] == []
    assert result["previous_version"] is None and result["version"] == SCHEMA_VERSION
    assert get_schema_version(engine) == SCHEMA_VERSION
    # Missing columns added (nullable), for every model.
    for table in Base.metadata.sorted_tables:
        assert _columns(engine, table.name) == {c.name for c in table.columns}, table.name
    assert {"sleep.average_spo2", "sleep_session.hr_data", "sleep_session.time_in_bed", "tag.end_time",
            "tag.comment"} <= set(result["added_columns"])
    # Missing tables created, existing ones kept.
    assert {"activity", "readiness", "workout", "heart_rate"} <= set(result["created_tables"])
    assert "sleep" not in result["created_tables"]
    # Missing indexes created.
    assert "ix_sleep_day" in _indexes(engine, "sleep")
    assert "ix_sleep_session_day" in _indexes(engine, "sleep_session")
    assert "ix_tag_start_time" in _indexes(engine, "tag")
    # Rows intact, new columns empty.
    assert _rows(engine, "SELECT id, day, score, contributors FROM sleep ORDER BY id") == before_sleep
    assert _rows(engine, "SELECT id, day, start_time, end_time, type, total_sleep_duration, average_hrv "
                         "FROM sleep_session") == before_session
    assert _rows(engine, "SELECT average_spo2 FROM sleep") == [(None,), (None,)]

    # The app's code works on it: the ORM writes every column, the data API reads it.
    with Session(engine) as session:
        session.add(SleepSession(id="n2", day=date(2026, 1, 3), type="long_sleep", time_in_bed=28000,
                                 hr_data=[{"timestamp": "2026-01-02T23:00:00-05:00", "value": 55.0}]))
        session.commit()
    from backend.src import data_api

    monkeypatch.setattr(data_api, "_engine", lambda: engine)
    night = data_api.get_night("2026-01-03")
    assert night["prev_day"] == "2026-01-02"
    assert night["sessions"][0]["heart_rate"] == [{"t": "2026-01-02T23:00:00", "v": 55.0}]
    assert data_api.list_tags()["tags"][0]["night_day"] == "2026-01-02"


def test_migrations_are_idempotent(tmp_path):
    engine = _older_schema(tmp_path / "old.db")
    run_migrations(engine)
    again = run_migrations(engine)
    assert again["previous_version"] == again["version"] == SCHEMA_VERSION
    for key in ("created_tables", "added_columns", "created_indexes", "steps", "errors"):
        assert again[key] == [], key


def test_empty_database_file(tmp_path):
    engine = _engine(tmp_path / "new.db")
    result = run_migrations(engine)
    assert set(result["created_tables"]) == set(Base.metadata.tables)
    assert result["added_columns"] == [] and result["errors"] == []
    assert get_schema_version(engine) == SCHEMA_VERSION
    assert "ix_tag_start_time" in _indexes(engine, "tag")
    assert run_migrations(engine)["created_indexes"] == []


def test_current_schema_only_gains_the_extra_indexes(tmp_path):
    engine = _engine(tmp_path / "current.db")
    Base.metadata.create_all(engine)  # what init_db made before migrations existed
    result = run_migrations(engine)
    assert result["created_tables"] == [] and result["added_columns"] == []
    assert result["created_indexes"] == ["ix_tag_start_time"]


def test_a_failing_index_does_not_stop_startup(tmp_path):
    engine = _engine(tmp_path / "dupes.db")
    with engine.begin() as conn:
        conn.execute(text("CREATE TABLE sleep (id VARCHAR NOT NULL PRIMARY KEY, day DATE NOT NULL, score INTEGER)"))
        conn.execute(text("INSERT INTO sleep VALUES ('a', '2026-01-01', 70), ('b', '2026-01-01', 71)"))
    result = run_migrations(engine)  # the unique day index can't be built over duplicate days
    assert any(e.startswith("ix_sleep_day") for e in result["errors"])
    assert "sleep.contributors" in result["added_columns"]
    assert "ix_tag_start_time" in result["created_indexes"]
    assert _rows(engine, "SELECT COUNT(*) FROM sleep") == [(2,)]
    assert get_schema_version(engine) == SCHEMA_VERSION


def test_numbered_steps_run_once(tmp_path, monkeypatch):
    engine = _engine(tmp_path / "steps.db")
    run_migrations(engine)
    calls = []

    def step_two(conn):
        calls.append(2)
        conn.execute(text("UPDATE tag SET comment = '' WHERE comment IS NULL"))

    monkeypatch.setattr(migrations, "STEPS", {2: step_two})
    monkeypatch.setattr(migrations, "SCHEMA_VERSION", 2)
    first = run_migrations(engine)
    assert first["steps"] == [2] and first["previous_version"] == 1 and first["version"] == 2
    second = run_migrations(engine)
    assert second["steps"] == [] and calls == [2]
    assert get_schema_version(engine) == 2


def test_a_failing_step_is_retried_next_start(tmp_path, monkeypatch):
    engine = _engine(tmp_path / "fail.db")

    def broken(conn):
        raise RuntimeError("boom")

    monkeypatch.setattr(migrations, "STEPS", {2: broken})
    monkeypatch.setattr(migrations, "SCHEMA_VERSION", 2)
    result = run_migrations(engine)
    assert result["errors"] == ["step 2: RuntimeError"]
    assert result["version"] == 0
    monkeypatch.setattr(migrations, "STEPS", {2: lambda conn: None})
    assert run_migrations(engine)["version"] == 2


# --- Columns added to an existing table ---------------------------------------------------------


def _alter_statements(engine, run):
    """The ALTER TABLE statements `run` sends to the database, as the driver receives them, in order."""
    seen = []

    def record(conn, cursor, statement, parameters, context, executemany):
        if statement.startswith("ALTER TABLE"):
            seen.append(statement)

    event.listen(engine, "before_cursor_execute", record)
    try:
        run()
    finally:
        event.remove(engine, "before_cursor_execute", record)
    return seen


ALLOW_NO_GIT_ENV = "CRACKED_OURA_ALLOW_NO_GIT"


def _without_git_history(reason):
    """Fails the test loudly; skips it only when CRACKED_OURA_ALLOW_NO_GIT=1 says to (e.g. a source archive)."""
    if os.environ.get(ALLOW_NO_GIT_ENV) == "1":
        pytest.skip(f"{reason} (skipped because {ALLOW_NO_GIT_ENV}=1)")
    pytest.fail(f"{reason}: this test needs git and the repository's history. Set {ALLOW_NO_GIT_ENV}=1 to skip "
                "it on purpose.", pytrace=False)


def _models_at(commit):
    """The declarative Base of backend/src/models.py as it was at `commit`, read from git."""
    try:
        shown = subprocess.run(["git", "show", f"{commit}:backend/src/models.py"], cwd=REPO_ROOT,
                               capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        _without_git_history("git is not available")
    if shown.returncode != 0:
        _without_git_history(f"commit {commit} is not in this checkout")
    module = types.ModuleType(f"models_at_{commit}")
    exec(compile(shown.stdout, f"{commit}:backend/src/models.py", "exec"), module.__dict__)
    return module.Base


# Recorded with migrations.py as it was before literal defaults were added (6a20a80), by this same test.
MAIN_3BFBBF8_ALTERS = 106
MAIN_3BFBBF8_ALTERS_SHA256 = "94d8b8887b72e49829eadbeea973b15f25d65d2c66a51b8c3167c9d1571f9c0c"


def test_ddl_for_the_models_of_3bfbbf8_is_byte_identical(tmp_path, monkeypatch):
    # Every table of main's models at 3bfbbf8 exists with its key columns only, so run_migrations has to add
    # every other column of every table. None of them has a server default: the statements must be exactly
    # the ones the older migrations.py sent.
    old_base = _models_at("3bfbbf8")
    assert not any(c.server_default is not None for t in old_base.metadata.sorted_tables for c in t.columns)
    engine = _engine(tmp_path / "keys_only.db")
    keys_only = MetaData()
    for table in old_base.metadata.sorted_tables:
        Table(table.name, keys_only, *(Column(c.name, c.type, primary_key=True) for c in table.primary_key))
    keys_only.create_all(engine)
    monkeypatch.setattr(migrations, "Base", old_base)
    result = {}

    statements = _alter_statements(engine, lambda: result.update(run_migrations(engine)))

    assert result["errors"] == []
    expected = [f"{t.name}.{c.name}" for t in old_base.metadata.sorted_tables for c in t.columns if not c.primary_key]
    assert result["added_columns"] == expected and len(statements) == len(expected) == MAIN_3BFBBF8_ALTERS
    assert not any("DEFAULT" in ddl or "NOT NULL" in ddl for ddl in statements)
    assert statements[0] == "ALTER TABLE activity ADD COLUMN day DATE"
    assert hashlib.sha256("\n".join(statements).encode()).hexdigest() == MAIN_3BFBBF8_ALTERS_SHA256
    info = _rows(engine, "PRAGMA table_info(heart_rate)")  # NOT NULL in the models, still added nullable
    assert [(c[1], c[3], c[4]) for c in info if not c[5]] == [("bpm", 0, None), ("source", 0, None)]


# Literal server defaults that must arrive as the same text, whatever they hold.
LITERALS = {
    "plain": "0", "object": "{}", "empty": "", "quote": "it's", "quotes": "''", "double": 'say "hi"',
    "colon": "a :name b", "percent": "100%s", "mark": "?", "inject": "x'); DROP TABLE thing; --",
    "backslash": "a\\b", "newline": "a\nb", "accent": "café", "number": "-12.5",
}


def _thing_database(path):
    engine = _engine(path)
    with engine.begin() as conn:
        conn.execute(text("CREATE TABLE thing (id INTEGER NOT NULL PRIMARY KEY)"))
        conn.execute(text("CREATE TABLE other (id INTEGER NOT NULL PRIMARY KEY)"))
        conn.execute(text("INSERT INTO thing VALUES (1), (2)"))
        conn.execute(text("INSERT INTO other VALUES (7)"))
    return engine


def _use_models(monkeypatch, *columns):
    metadata = MetaData()
    Table("thing", metadata, Column("id", Integer, primary_key=True), *columns)
    Table("other", metadata, Column("id", Integer, primary_key=True))
    monkeypatch.setattr(migrations, "Base", types.SimpleNamespace(metadata=metadata))
    return metadata


def test_not_null_columns_with_a_literal_default_are_added_not_null_with_it(tmp_path, monkeypatch):
    engine = _thing_database(tmp_path / "literal.db")
    _use_models(monkeypatch,
                Column("count", Integer, nullable=False, server_default="0"),
                Column("doc", JSON, nullable=False, server_default="{}"),
                *(Column(name, String, nullable=False, server_default=value) for name, value in LITERALS.items()))
    result = {}

    statements = _alter_statements(engine, lambda: result.update(run_migrations(engine)))

    assert result["errors"] == []
    assert result["added_columns"] == ["thing.count", "thing.doc"] + [f"thing.{name}" for name in LITERALS]
    assert statements[:2] == ["ALTER TABLE thing ADD COLUMN count INTEGER NOT NULL DEFAULT '0'",
                              "ALTER TABLE thing ADD COLUMN doc JSON NOT NULL DEFAULT '{}'"]
    assert "ALTER TABLE thing ADD COLUMN quote VARCHAR NOT NULL DEFAULT 'it''s'" in statements
    info = {c[1]: (c[2], c[3], c[4]) for c in _rows(engine, "PRAGMA table_info(thing)")}
    assert info["count"] == ("INTEGER", 1, "'0'") and info["doc"] == ("JSON", 1, "'{}'")
    # The existing rows hold the defaults: an integer 0, and each text exactly as the model spells it.
    assert _rows(engine, "SELECT id, count, typeof(count), doc, typeof(doc) FROM thing ORDER BY id") == [
        (1, 0, "integer", "{}", "text"), (2, 0, "integer", "{}", "text")]
    names = list(LITERALS)
    for row in _rows(engine, f"SELECT {', '.join(names)} FROM thing"):
        assert dict(zip(names, row)) == LITERALS
    # ...and so does a row inserted later; NULL is refused.
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO thing (id) VALUES (3)"))
    assert dict(zip(names, _rows(engine, f"SELECT {', '.join(names)} FROM thing WHERE id = 3")[0])) == LITERALS
    for column in ["count", "doc"] + names:
        with engine.connect() as conn:
            with pytest.raises(IntegrityError, match="NOT NULL"):
                conn.execute(text(f"UPDATE thing SET {column} = NULL"))
    # Nothing else was touched, and the upgraded table is declared as create_all declares a fresh one.
    assert _rows(engine, "SELECT * FROM other") == [(7,)] and _columns(engine, "other") == {"id"}
    fresh = _engine(tmp_path / "fresh.db")
    migrations.Base.metadata.create_all(fresh)
    assert _rows(engine, "PRAGMA table_info(thing)") == _rows(fresh, "PRAGMA table_info(thing)")
    assert run_migrations(engine)["added_columns"] == []


def test_columns_without_a_literal_default_are_added_as_before(tmp_path, monkeypatch):
    engine = _thing_database(tmp_path / "fallback.db")
    _use_models(monkeypatch,
                Column("bare", Integer, nullable=False),                                    # no default at all
                Column("python_value", Integer, nullable=False, default=0),                  # Python side only
                Column("python_call", JSON, nullable=False, default=dict),
                Column("expression", Integer, nullable=False, server_default=text("(1 + 1)")),
                Column("function", String, nullable=False, server_default=func.current_timestamp()),
                Column("fetched", Integer, nullable=False, server_default=FetchedValue()),
                Column("nul", String, nullable=False, server_default="a\x00b"),
                Column("optional", Integer, nullable=True, server_default="5"),              # nullable: as before
                Column("plain", String))
    result = {}

    statements = _alter_statements(engine, lambda: result.update(run_migrations(engine)))

    assert result["errors"] == []
    assert statements == [
        "ALTER TABLE thing ADD COLUMN bare INTEGER",
        "ALTER TABLE thing ADD COLUMN python_value INTEGER",
        "ALTER TABLE thing ADD COLUMN python_call JSON",
        "ALTER TABLE thing ADD COLUMN expression INTEGER",
        "ALTER TABLE thing ADD COLUMN function VARCHAR",
        "ALTER TABLE thing ADD COLUMN fetched INTEGER",
        "ALTER TABLE thing ADD COLUMN nul VARCHAR",
        "ALTER TABLE thing ADD COLUMN optional INTEGER",
        "ALTER TABLE thing ADD COLUMN plain VARCHAR",
    ]
    info = _rows(engine, "PRAGMA table_info(thing)")[1:]
    assert [(c[3], c[4]) for c in info] == [(0, None)] * 9  # all nullable, none with a default
    assert _rows(engine, "SELECT * FROM thing ORDER BY id") == [(1,) + (None,) * 9, (2,) + (None,) * 9]


def test_a_computed_column_is_not_given_a_default(tmp_path, monkeypatch):
    # Its "server default" is the generation expression, not a literal: it is added by the old statement
    # (a plain nullable column, as before this rule existed), and the next column still gets its default.
    engine = _thing_database(tmp_path / "computed.db")
    _use_models(monkeypatch, Column("twice", Integer, Computed("id * 2"), nullable=False),
                Column("count", Integer, nullable=False, server_default="0"))
    result = {}
    statements = _alter_statements(engine, lambda: result.update(run_migrations(engine)))
    assert statements == ["ALTER TABLE thing ADD COLUMN twice INTEGER",
                          "ALTER TABLE thing ADD COLUMN count INTEGER NOT NULL DEFAULT '0'"]
    assert result["added_columns"] == ["thing.twice", "thing.count"] and result["errors"] == []


def test_log_says_nullable_only_for_columns_added_nullable(tmp_path, monkeypatch, caplog):
    engine = _thing_database(tmp_path / "log.db")
    _use_models(monkeypatch, Column("bare", Integer, nullable=False),
                Column("count", Integer, nullable=False, server_default="0"))
    with caplog.at_level("INFO", logger="Migrations"):
        run_migrations(engine)
    notes = [r.getMessage() for r in caplog.records if "as nullable" in r.getMessage()]
    assert len(notes) == 1 and "thing.bare" in notes[0]


@pytest.mark.usefixtures("app")
def test_init_db_runs_the_migrations():
    from backend.src.database import engine

    assert get_schema_version(engine) == SCHEMA_VERSION
    assert "ix_tag_start_time" in _indexes(engine, "tag")


# --- ring_decode_state built nullable by an early WP1a branch (final audit critic-live-db-intermediate-schema-1) ---

# The table as the chain 401 -> 3ae -> 075 -> 885 of that branch left it (/tmp/ring-audit/critic/
# live-db-intermediate-schema, case c_401_3ae_075_885): the four columns added later, nullable, no default.
_NULLABLE_STATE = """CREATE TABLE ring_decode_state (
    ring_id INTEGER NOT NULL, decoder_version INTEGER NOT NULL, pending BOOLEAN NOT NULL,
    last_batch_pk INTEGER DEFAULT '0' NOT NULL, redecode_from_ms BIGINT, fail_count INTEGER DEFAULT '0' NOT NULL,
    next_try_at_ms BIGINT, failed_chunks JSON DEFAULT '{}' NOT NULL, last_run_at_ms BIGINT, last_ok_at_ms BIGINT,
    last_error TEXT, undated_records INTEGER DEFAULT '0' NOT NULL,
    outside_interval_records INTEGER DEFAULT '0' NOT NULL, approx_dated_records INTEGER DEFAULT '0' NOT NULL,
    collided_rows INTEGER DEFAULT '0' NOT NULL,
    ambiguous_records INTEGER DEFAULT '0' NOT NULL, lock_stops INTEGER DEFAULT '0' NOT NULL, collided_by_chunk JSON,
    zone_data_version VARCHAR, undated_windows INTEGER, far_windows INTEGER, redecode_requests INTEGER,
    PRIMARY KEY (ring_id))"""
_STATE_ROWS = [  # one row with NULL in the four columns, one with values in all of them
    {"ring_id": 1, "decoder_version": 3, "pending": 1, "last_batch_pk": 7, "redecode_from_ms": 1_770_000_000_000,
     "failed_chunks": '{"2026-02-02": {"fails": 1}}', "last_error": "busy", "undated_records": 4, "lock_stops": 2,
     "collided_by_chunk": None, "zone_data_version": "2025b", "undated_windows": None, "far_windows": None,
     "redecode_requests": None},
    {"ring_id": 2, "decoder_version": 3, "pending": 0, "last_batch_pk": 9, "redecode_from_ms": None,
     "failed_chunks": "{}", "last_error": None, "undated_records": 0, "lock_stops": 0,
     "collided_by_chunk": '{"2026-02-09": 3}', "zone_data_version": None, "undated_windows": 5, "far_windows": 6,
     "redecode_requests": 8},
]


def _state_table(engine):
    with engine.connect() as conn:
        sql = conn.execute(text("SELECT sql FROM sqlite_master WHERE name = 'ring_decode_state'")).scalar()
        info = [tuple(r) for r in conn.execute(text("PRAGMA table_info(ring_decode_state)"))]
        rows = [dict(r._mapping) for r in conn.execute(text("SELECT * FROM ring_decode_state ORDER BY ring_id"))]
    return sql, info, rows


def _nullable_state_db(path):
    engine = _engine(path)
    run_migrations(engine)
    with engine.begin() as conn:
        conn.execute(text("DROP TABLE ring_decode_state"))
        conn.execute(text(_NULLABLE_STATE))
        for row in _STATE_ROWS:
            conn.execute(text(f"INSERT INTO ring_decode_state ({', '.join(row)}) VALUES "
                              f"({', '.join(':' + k for k in row)})"), row)
    return engine


def test_a_nullable_ring_decode_state_is_rebuilt_as_main_makes_it(tmp_path):
    fresh = _engine(tmp_path / "fresh.db")
    run_migrations(fresh)
    fresh_sql, fresh_info, _ = _state_table(fresh)
    engine = _nullable_state_db(tmp_path / "old.db")
    _, _, before = _state_table(engine)
    result = run_migrations(engine)
    assert result["repaired_tables"] == ["ring_decode_state"] and result["errors"] == []
    sql, info, after = _state_table(engine)
    assert (sql, info) == (fresh_sql, fresh_info)
    defaults = {"collided_by_chunk": "{}", "undated_windows": 0, "far_windows": 0, "redecode_requests": 0}
    assert after == [{k: (defaults[k] if v is None and k in defaults else v) for k, v in row.items()}
                     for row in before]
    assert after[1] == before[1]                                      # a row without NULLs is copied as it is
    assert _rows(engine, "SELECT name FROM sqlite_master WHERE name LIKE 'ring_decode_state%'") == [
        ("ring_decode_state",)]
    assert run_migrations(engine)["repaired_tables"] == []
    assert _state_table(engine) == (sql, info, after)


def test_a_correct_ring_decode_state_is_only_read(tmp_path):
    engine = _engine(tmp_path / "current.db")
    run_migrations(engine)
    with engine.begin() as conn:
        conn.execute(text("INSERT INTO ring_decode_state (ring_id, decoder_version, pending) VALUES (1, 0, 1)"))
    before = _state_table(engine)
    statements = []
    event.listen(engine, "before_cursor_execute",
                 lambda conn, cursor, statement, *args: statements.append(statement))
    result = run_migrations(engine)
    assert result["repaired_tables"] == [] and result["errors"] == []
    touching = [s for s in statements if "ring_decode_state" in s]
    assert "PRAGMA table_info(ring_decode_state)" in touching and all(s.startswith("PRAGMA ") for s in touching)
    assert "BEGIN IMMEDIATE" not in statements
    assert _state_table(engine) == before


def test_a_repair_that_fails_half_way_leaves_the_old_table(tmp_path, monkeypatch):
    engine = _nullable_state_db(tmp_path / "old.db")
    before = _state_table(engine)

    def crash(self, bind=None, checkfirst=False):
        raise RuntimeError("killed after the rename")

    monkeypatch.setattr(Table, "create", crash)
    result = run_migrations(engine)
    assert result["errors"] == ["ring_decode_state: RuntimeError"] and result["repaired_tables"] == []
    assert _state_table(engine) == before
    assert _rows(engine, "SELECT name FROM sqlite_master WHERE name LIKE 'ring_decode_state%'") == [
        ("ring_decode_state",)]
    monkeypatch.undo()
    assert run_migrations(engine)["repaired_tables"] == ["ring_decode_state"]
