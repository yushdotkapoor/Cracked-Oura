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
