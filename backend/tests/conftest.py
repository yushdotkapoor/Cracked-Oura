"""
Shared pytest setup.

Run from the repository root so `backend` is importable, with the data directory, HOME and GNUPGHOME
under /tmp, in parallel (pytest-xdist, one worker per CPU; the pytest_cmdline_main below adds --dist worksteal):
    D=$(mktemp -d /tmp/oura-tests.XXXXXX)
    CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto
or one test at a time in one process, for debugging (`-n 0`):
    CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n 0

The backend resolves its data directory and opens the database at import time,
so the environment is configured here, before any test module imports `backend`.
Every test process (the run, and each xdist worker) makes its own new data directory, HOME and GNUPGHOME
inside the ones given (in the system temp directory for one not given), refuses to run in the real home, and
removes the three when it ends.
"""
import fcntl
import os
import pwd
import shutil
import tempfile
from contextlib import contextmanager
from typing import Iterator, Optional

import pytest

_REAL_HOME = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
_WORKER = os.environ.get("PYTEST_XDIST_WORKER", "main")
_CLAIMS = []  # a descriptor of each directory this process claimed, locked until it exits
_MADE = []  # the directories this process made, removed when it ends (pytest_unconfigure)


def _outside_real_home(path: str) -> str:
    """`path` resolved; RuntimeError if that is the real home or inside it (~/.local/share/CrackedOura is)."""
    real = os.path.realpath(path)
    if real == _REAL_HOME or real.startswith(_REAL_HOME + os.sep):
        raise RuntimeError(f"Refusing to run the tests in {path}: it is in the real home {_REAL_HOME}. Set "
                           "CRACKED_OURA_DATA_DIR, HOME and GNUPGHOME to directories under /tmp.")
    return real


def _claim(path: str) -> None:
    """Locks the directory `path` for the life of this process; RuntimeError if another test process holds it."""
    fd = os.open(path, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise RuntimeError(f"Refusing to run the tests in {path}: another test process uses it.") from None
    _CLAIMS.append(fd)


def _own_dir(variable: str) -> str:
    """
    A new directory of this process only, inside the one the environment variable `variable` names (the system
    temp directory if none), claimed and set as `variable`. That one is checked before anything is made in it.
    Under xdist the controller, which runs no test, makes its own first, so each worker's is inside the controller's.
    """
    parent = _outside_real_home(os.environ.get(variable) or tempfile.gettempdir())
    os.makedirs(parent, mode=0o700, exist_ok=True)
    path = _outside_real_home(tempfile.mkdtemp(prefix=f"cracked-oura-test-{_WORKER}-", dir=parent))
    _MADE.append(path)
    _claim(path)
    os.environ[variable] = path
    return path


_DATA_DIR = _own_dir("CRACKED_OURA_DATA_DIR")
_own_dir("HOME")
_own_dir("GNUPGHOME")
os.environ["CRACKED_OURA_API_TOKEN"] = "test-token"

TEST_TOKEN = "test-token"


def pytest_unconfigure(config):
    """
    Removes the directories this process made. A worker's are inside the controller's, and the controller ends
    after its workers, so a worker killed before its own removal leaves nothing behind either.
    """
    for path in _MADE:
        shutil.rmtree(path, ignore_errors=True)


ALLOW_NO_GIT_ENV = "CRACKED_OURA_ALLOW_NO_GIT"


def without_git_history(reason):
    """Fails the test loudly; skips it only when CRACKED_OURA_ALLOW_NO_GIT=1 says to (e.g. a source archive)."""
    if os.environ.get(ALLOW_NO_GIT_ENV) == "1":
        pytest.skip(f"{reason} (skipped because {ALLOW_NO_GIT_ENV}=1)")
    pytest.fail(f"{reason}: this test needs git and the repository's history. Set {ALLOW_NO_GIT_ENV}=1 to skip "
                "it on purpose.", pytrace=False)


@pytest.hookimpl(wrapper=True)
def pytest_cmdline_main(config):
    """
    With -n (pytest-xdist) and no --dist, --dist worksteal: an idle worker takes tests still waiting on a busy one,
    so a few long tests do not hold up the run. Set here, not in addopts, so pytest also runs without xdist.
    """
    if getattr(config.option, "dist", None) == "no":  # xdist's default; no attribute without xdist
        config.option.dist = "worksteal"
    return (yield)


def pytest_collection_modifyitems(items):
    """
    The slowest test (2 to 3 minutes, mostly waiting on a server's decode loop) first, so under xdist it starts at
    once instead of after the tests before it in its worker's share, and the run takes little longer than it.
    """
    # shortcut: picked by name, so a rename only makes the run slower again; use a marker if more tests need it.
    items.sort(key=lambda item: item.name != "test_rehearsal_reimport_and_kills_match_an_uninterrupted_run")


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


class _Answer:
    """A status code and a body, as the removed web data routes answered."""

    def __init__(self, status_code: int, body: dict):
        self.status_code, self.body = status_code, body

    def json(self) -> dict:
        return self.body


class _Reads:
    """
    data_api's day and night reads and the metric overview, called directly (the phone's /api/app/v1 screens build
    on them). Each answers as the removed web routes did: 200 with the dict, 400 for a bad argument, 404 for no data.
    """

    @staticmethod
    def _call(fn, *args) -> _Answer:
        from backend.src import data_api

        try:
            return _Answer(200, fn(*args))
        except data_api.InvalidInput as e:
            return _Answer(400, {"detail": str(e)})
        except data_api.NotFound as e:
            return _Answer(404, {"detail": str(e)})

    def day(self, day: str) -> _Answer:
        from backend.src import data_api

        return self._call(data_api.get_day, day)

    def night(self, day: str) -> _Answer:
        from backend.src import data_api

        return self._call(data_api.get_night, day)

    def overview(self) -> _Answer:
        from backend.src import data_api

        return self._call(data_api.metrics_overview)


@pytest.fixture
def reads(app):
    return _Reads()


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
    "ring_activity_5min", "ring_met_5min", "health_steps", "health_workout",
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

def plant_special_file(path, kind: str) -> None:
    """Puts a dangling symbolic link ("dangling") or a FIFO ("fifo") at `path`, replacing any file there."""
    if os.path.lexists(path):
        os.remove(path)
    if kind == "dangling":
        os.symlink(os.path.join(os.path.dirname(path), "missing-target"), path)
    else:
        os.mkfifo(path, 0o600)


def call_without_blocking(call, fifo_path, seconds: float = 5.0):
    """
    Runs `call()` in a thread and returns ("returned", value) or ("raised", exception class), or fails the test
    when it is still running after `seconds`: a reader stuck on the FIFO at `fifo_path` is then released.
    """
    import threading

    out = []

    def run():
        try:
            out.append(("returned", call()))
        except BaseException as e:  # what the call raised is the result
            out.append(("raised", type(e)))

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    thread.join(seconds)
    if thread.is_alive():
        try:
            os.close(os.open(fifo_path, os.O_WRONLY | os.O_NONBLOCK))  # gives the stuck reader its EOF
        except OSError:
            pass
        thread.join(seconds)
        pytest.fail(f"the call blocked on {fifo_path}")
    return out[0]


RING_READING_TABLES = ("heart_rate", "temperature", "ring_battery", "ring_activity_5min", "ring_met_5min")
RING_FILES = ("ring_keys.json", "ring_devices.json", "backup_status.json", "instance_role")
RING_CACHED_MODULES = ("backend.src.ring.devices", "backend.src.ring.keys", "backend.src.ring.role")


def _clear_ring_state() -> None:
    """
    Empties the ring tables, deletes ring rows from the reading tables and ring sessions, removes the
    ring files, the sync logs, the gesture recordings and the role marker, and clears the module state of ring.devices, ring.keys
    and ring.role. Rows from an export (ring_id null, other session ids) are kept.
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
    for name in ("sync_logs", "gesture_recordings"):
        shutil.rmtree(os.path.join(data_dir, name), ignore_errors=True)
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
