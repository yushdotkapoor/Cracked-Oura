"""
Shared pytest setup.

Run from the repository root so `backend` is importable:
    backend/venv/bin/python -m pytest backend/tests

The backend resolves its data directory and opens the database at import time,
so the environment is configured here, before any test module imports `backend`.
"""
import os
import tempfile

import pytest

_DATA_DIR = tempfile.mkdtemp(prefix="cracked-oura-test-")
os.environ["CRACKED_OURA_DATA_DIR"] = _DATA_DIR
os.environ["CRACKED_OURA_API_TOKEN"] = "test-token"

TEST_TOKEN = "test-token"


@pytest.fixture(scope="session")
def data_dir() -> str:
    """The temporary data directory used for this test session."""
    return _DATA_DIR


@pytest.fixture(scope="session")
def app():
    """The FastAPI app with the database schema created (lifespan is not run)."""
    from backend.src.api.main import app as fastapi_app
    from backend.src.database import init_db

    init_db()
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
_DATA_TABLES = (
    "sleep", "readiness", "activity", "resilience", "sleep_session", "workout", "meditation",
    "heart_rate", "temperature", "ring_battery", "ring_configuration", "tag", "cardiovascular_age",
)


@pytest.fixture(scope="module")
def seeded_db(app, tmp_path_factory):
    """
    Fills the test database with the synthetic export (see backend/src/devtools/synthetic_export.py,
    KNOWN_EFFECTS lists the planted effects) for one test module, then empties the data tables again.
    """
    from datetime import date

    from sqlalchemy import text

    from backend.src.database import engine
    from backend.src.devtools.synthetic_export import write_zip
    from backend.src.sync import ingest_export

    zip_path = tmp_path_factory.mktemp("synthetic") / "export.zip"
    write_zip(str(zip_path), days=SYNTHETIC_DAYS, end=date.fromisoformat(SYNTHETIC_END), seed=7)
    ingest_export(str(zip_path))
    end = date.fromisoformat(SYNTHETIC_END)
    yield {"start": date.fromordinal(end.toordinal() - SYNTHETIC_DAYS + 1), "end": end}
    with engine.begin() as conn:
        for table in _DATA_TABLES:
            conn.execute(text(f"DELETE FROM {table}"))
