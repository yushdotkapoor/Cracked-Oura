"""Schema migrations: older databases gain the new columns and indexes, data stays intact."""
from datetime import date

import pytest
from sqlalchemy import create_engine, inspect, text
from sqlalchemy.orm import Session

from backend.src import migrations
from backend.src.migrations import SCHEMA_VERSION, get_schema_version, run_migrations
from backend.src.models import Base, SleepSession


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


@pytest.mark.usefixtures("app")
def test_init_db_runs_the_migrations():
    from backend.src.database import engine

    assert get_schema_version(engine) == SCHEMA_VERSION
    assert "ix_tag_start_time" in _indexes(engine, "tag")
