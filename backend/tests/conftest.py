"""
Shared pytest setup.

Run from the repository root so `backend` is importable:
    backend/venv/bin/python -m pytest backend/tests

The backend resolves its data directory and opens the database at import time,
so the environment is configured here, before any test module imports `backend`.
"""
import os
import tempfile
from contextlib import contextmanager
from typing import Iterator, Optional

import pytest

_DATA_DIR = tempfile.mkdtemp(prefix="cracked-oura-test-")
os.environ["CRACKED_OURA_DATA_DIR"] = _DATA_DIR
os.environ["CRACKED_OURA_API_TOKEN"] = "test-token"

TEST_TOKEN = "test-token"


@pytest.fixture(scope="session")
def data_dir() -> str:
    """The temporary data directory used for this test session."""
    return _DATA_DIR


def _test_data_dir_in_use() -> str:
    """
    The data directory of the open database, after checking that it is this session's temp dir. Every
    fixture that writes to or empties the database calls it first and raises rather than touch another one
    (for example when the database module was imported against another directory before this file).
    """
    from backend.src import database

    data_dir = os.path.realpath(str(database.BASE_DIR))
    if data_dir != os.path.realpath(_DATA_DIR) or os.path.dirname(os.path.realpath(database.DB_PATH)) != data_dir:
        raise RuntimeError("Refusing to touch the database: it is not in the test data directory.")
    return data_dir


def _init_test_database() -> None:
    """Creates and migrates the schema, in the test data directory only."""
    from backend.src.database import init_db

    _test_data_dir_in_use()
    init_db()


@pytest.fixture(scope="session")
def app():
    """The FastAPI app with the database schema created (lifespan is not run)."""
    from backend.src.api.main import app as fastapi_app

    _init_test_database()
    return fastapi_app


@pytest.fixture
def client(app):
    """A TestClient that authenticates with the desktop launch token."""
    from fastapi.testclient import TestClient

    return TestClient(app, headers={"Authorization": f"Bearer {TEST_TOKEN}"})


@pytest.fixture
def anon_client(app):
    """A TestClient with no credentials."""
    from fastapi.testclient import TestClient

    return TestClient(app)


# Synthetic data: 240 days ending on this fixed date, generated with seed 7.
SYNTHETIC_END = "2026-11-30"
SYNTHETIC_DAYS = 240
RING_TABLES = (
    "ring_device", "ring_upload_batch", "ring_record", "ring_phone_anchor", "ring_timezone",
    "ring_decode_state", "ring_decode_error",
)
_DATA_TABLES = (
    "sleep", "readiness", "activity", "resilience", "sleep_session", "workout", "meditation",
    "heart_rate", "temperature", "ring_battery", "ring_configuration", "tag", "cardiovascular_age",
) + RING_TABLES


def _empty_data_tables() -> None:
    """Deletes every row of the data tables, in the test data directory only."""
    from sqlalchemy import text

    from backend.src.database import engine

    _test_data_dir_in_use()
    with engine.begin() as conn:
        for table in _DATA_TABLES:
            conn.execute(text(f"DELETE FROM {table}"))


def _seed_test_database(zip_dir) -> dict:
    """Imports the synthetic export, in the test data directory only; returns its first and last day."""
    from datetime import date

    from backend.src.devtools.synthetic_export import write_zip
    from backend.src.sync import ingest_export

    _test_data_dir_in_use()
    zip_path = zip_dir / "export.zip"
    write_zip(str(zip_path), days=SYNTHETIC_DAYS, end=date.fromisoformat(SYNTHETIC_END), seed=7)
    ingest_export(str(zip_path))
    end = date.fromisoformat(SYNTHETIC_END)
    return {"start": date.fromordinal(end.toordinal() - SYNTHETIC_DAYS + 1), "end": end}


@pytest.fixture(scope="module")
def seeded_db(app, tmp_path_factory):
    """
    Fills the test database with the synthetic export (see backend/src/devtools/synthetic_export.py,
    KNOWN_EFFECTS lists the planted effects) for one test module, then empties the data tables again.
    """
    yield _seed_test_database(tmp_path_factory.mktemp("synthetic"))
    _empty_data_tables()


# --- Ring upload (WP1a) ---

RING_READING_TABLES = ("heart_rate", "temperature", "ring_battery")
RING_FILES = ("ring_keys.json", "ring_devices.json", "backup_status.json", "instance_role")
RING_CACHED_MODULES = ("backend.src.ring.devices", "backend.src.ring.keys")


def _clear_ring_state() -> None:
    """
    Empties the ring tables, deletes ring rows from the reading tables and ring sessions, removes the
    ring files and the role marker, and clears the module caches of ring.devices and ring.keys.
    Rows from an export (ring_id null, other session ids) are kept.
    """
    import sys

    from sqlalchemy import text

    from backend.src.database import engine

    data_dir = _test_data_dir_in_use()
    with engine.begin() as conn:
        for table in RING_TABLES:
            conn.execute(text(f"DELETE FROM {table}"))
        for table in RING_READING_TABLES:
            conn.execute(text(f"DELETE FROM {table} WHERE ring_id IS NOT NULL"))
        conn.execute(text("DELETE FROM sleep_session WHERE substr(id, 1, 5) = 'ring-'"))
        # Ids restart for each test (the AUTOINCREMENT tables remember their highest id otherwise).
        if conn.execute(text("SELECT 1 FROM sqlite_master WHERE name = 'sqlite_sequence'")).first():
            names = ", ".join(f"'{t}'" for t in RING_TABLES)
            conn.execute(text(f"DELETE FROM sqlite_sequence WHERE name IN ({names})"))
    for name in RING_FILES:
        try:
            os.remove(os.path.join(data_dir, name))
        except FileNotFoundError:
            pass
    for module_name in RING_CACHED_MODULES:
        module = sys.modules.get(module_name)
        if module is not None:  # not imported yet: nothing cached
            module._reset_for_tests()


class RingEnv:
    """What `ring_env` yields: the data directory and a way to set the role marker."""

    def __init__(self, data_dir: str) -> None:
        self.data_dir = data_dir

    def set_role(self, role: Optional[str]) -> None:
        """Writes `role` to the marker as given (no validation, so a test can plant a bad one); None removes it."""
        path = os.path.join(self.data_dir, "instance_role")
        if role is None:
            try:
                os.remove(path)
            except FileNotFoundError:
                pass
            return
        with open(path, "w", encoding="utf-8") as f:
            f.write(f"{role}\n")


@contextmanager
def _ring_env_context() -> Iterator[RingEnv]:
    """Clean ring state, role "live"; on leaving, also after an error, clean ring state again."""
    _clear_ring_state()
    env = RingEnv(_test_data_dir_in_use())
    env.set_role("live")
    try:
        yield env
    finally:
        _clear_ring_state()


@pytest.fixture
def ring_env(app):
    """
    For every ring test that touches the database, a file in the data directory, or the role: clean
    ring state before and after the test, with the role "live" unless the test sets another.
    """
    with _ring_env_context() as env:
        yield env
