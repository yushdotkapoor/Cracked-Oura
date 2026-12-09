"""
WP4, the import guard: tests for behaviour that mutants showed the tests in test_ring_guards.py left open.

- base.py `_delete_stale` undoes its own transaction when the re-decode request fails after the DELETE ran;
  the parser's per-file rollback must not be the only thing that keeps the rows.
- base.py `_DELETE_SLICE` stays under SQLite's default limit of bound variables, checked by a real phase-2
  delete over more stamps than that limit at the real slice size.
- sync.py `_verdict`: the first verdict that applies wins ("expired" before "older_than_last_import").
- activity.py `process_stress` fails its file when its commit fails, as every other processor does.
- sync.py `_import_completed` writes `last_completed_ms` first and removes the kept copies afterwards; the
  expiry pass removes copies made before it (amendment 16 D-1 points 3 and 4).
"""
import io
import json
import math
import os
import sqlite3
import subprocess
import sys
import zipfile
from datetime import datetime, timedelta
from pathlib import Path
from types import SimpleNamespace

import pytest
from sqlalchemy import create_engine, event
from sqlalchemy.exc import OperationalError

import test_ring_guards as guards
from conftest import _empty_data_tables

# SQLITE_MAX_VARIABLE_NUMBER of a stock SQLite build since 3.32.0. The test venv's library is built with a
# higher limit (250000), so the scratch database lowers its connections to the stock value: a build that
# keeps the default must run every phase-2 delete too.
SQLITE_DEFAULT_MAX_VARIABLES = 32766


@pytest.fixture
def guard_env(ring_env):
    """Empty data tables, clean ring state and no retry copies, before and after (as test_ring_guards)."""
    _empty_data_tables()
    guards._clear_retry_state(ring_env.data_dir)
    yield ring_env
    _empty_data_tables()
    guards._clear_retry_state(ring_env.data_dir)


@pytest.fixture
def retry(app, tmp_path, monkeypatch):
    """A scratch data directory for the retry files, a settable clock and a stub import (as test_ring_guards)."""
    from backend.src import sync
    from backend.src.ingestion import OuraParser

    data = tmp_path / "data"
    data.mkdir(mode=0o700)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(data))
    clock = guards.Clock(1_800_000_000_000)
    monkeypatch.setattr(sync, "_now_ms", clock)
    stub = guards.StubImport()
    monkeypatch.setattr(OuraParser, "parse_zip", stub)

    def make(name: str, content: bytes) -> str:
        path = tmp_path / name
        path.write_bytes(content)
        return str(path)

    def fail(path: str, **kwargs):
        stub.error = RuntimeError("the import failed")
        with pytest.raises(RuntimeError):
            sync.ingest_export(path, **kwargs)
        stub.error = None

    def names() -> list:
        directory = data / "import_retry"
        return sorted(p.name for p in directory.iterdir()) if directory.is_dir() else []

    return SimpleNamespace(data=data, dir=data / "import_retry", clock=clock, make=make, fail=fail, names=names,
                           sync=sync)


A, B, C = guards.A, guards.B, guards.C
SHA_A, SHA_B, SHA_C = guards.SHA_A, guards.SHA_B, guards.SHA_C
HOUR_MS = 3_600_000


# --- 1. A failed re-decode request undoes its own delete ---

def test_failed_request_statement_leaves_the_deleted_rows_after_the_next_commit(guard_env, tmp_path, monkeypatch):
    """
    The DELETE of a phase-2 transaction removed rows, then the re-decode request failed. `_delete_stale` must
    roll back itself: otherwise the DELETE stays pending in the session and the next commit in that session
    (the next file's) makes it permanent, readings deleted with no request for the ring to fill them.
    """
    from backend.src.database import SessionLocal
    from backend.src.ingestion import base
    from backend.src.models import HeartRate, Temperature
    from backend.src.ring.db import sql_datetime

    export = guards.export_1()
    guards.run_import(tmp_path, export)
    ring = guards.add_ring("AAA1", cutover_ms=5000, collided=1)
    before = guards.dump_all()
    stamps = sorted(export.local(t) for t in export.hr)
    monkeypatch.setattr(base, "_REDECODE_REQUEST", "UPDATE no_such_table SET x = 1")
    later = datetime(2026, 2, 1, 12, 0)  # a temperature no export has

    session = SessionLocal()
    try:
        parser = base.IngestionBase(session)
        with pytest.raises(OperationalError, match="no_such_table"):
            # ten stored stamps are not kept: the DELETE removes them, then the request statement fails
            parser._delete_stale(HeartRate, stamps[0], stamps[-1] + timedelta(seconds=1), stamps[10:])
        parser._upsert(Temperature, [{"timestamp": later, "skin_temp": 30.5}], ["timestamp"])  # commits
    finally:
        session.close()

    after = guards.dump_all()
    assert after["heart_rate"] == before["heart_rate"]  # all 300 readings, the ten "stale" ones too
    assert len(after["heart_rate"]) == 300
    assert after["temperature"] == {**before["temperature"], sql_datetime(later): (30.5, None)}  # it committed
    assert guards.decode_state(ring) == (0, None, 0)


# --- 2. The delete slice and SQLite's limit of bound variables ---

def test_delete_slice_stays_under_sqlites_default_variable_limit():
    from backend.src.ingestion.base import IngestionBase

    # One phase-2 DELETE binds the slice's stamps and its two bounds.
    assert 0 < IngestionBase._DELETE_SLICE
    assert IngestionBase._DELETE_SLICE + 2 <= SQLITE_DEFAULT_MAX_VARIABLES


def test_phase_2_over_more_stamps_than_sqlites_limit_at_the_real_slice_size(tmp_path):
    """
    A scratch database whose connections allow only SQLite's default 32,766 bound variables. A first import
    stores 40,000 readings and 33,000 others between them; a second one keeps only the 40,000. At the real
    slice size every DELETE stays under the limit and every stale row goes.
    """
    from sqlalchemy.orm import Session

    from backend.src.ingestion.base import IngestionBase
    from backend.src.models import Base, HeartRate
    from backend.src.ring.db import sql_datetime

    engine = create_engine(f"sqlite:///{tmp_path / 'scratch.db'}")

    @event.listens_for(engine, "connect")
    def stock_limit(dbapi_connection, _record):
        dbapi_connection.setlimit(sqlite3.SQLITE_LIMIT_VARIABLE_NUMBER, SQLITE_DEFAULT_MAX_VARIABLES)

    delete_binds = []

    @event.listens_for(engine, "before_cursor_execute")
    def count(conn, cursor, statement, parameters, context, executemany):
        if statement.lstrip().upper().startswith("DELETE"):
            delete_binds.append(len(parameters))

    try:
        Base.metadata.create_all(engine)
        with engine.connect() as conn:  # the limit is in force: one variable more is refused
            n = SQLITE_DEFAULT_MAX_VARIABLES + 1
            with pytest.raises(OperationalError, match="too many SQL variables"):
                conn.exec_driver_sql("SELECT " + ", ".join(["?"] * n), tuple(range(n)))

        start = datetime(2026, 1, 1)
        kept = [start + timedelta(seconds=10 * i) for i in range(40_000)]
        stale = [start + timedelta(seconds=10 * i + 5) for i in range(33_000)]
        assert len(kept) > SQLITE_DEFAULT_MAX_VARIABLES and len(stale) > SQLITE_DEFAULT_MAX_VARIABLES
        with Session(engine) as session:
            parser = IngestionBase(session)
            parser._replace_readings(HeartRate, [{"timestamp": t, "bpm": 60, "source": "old"} for t in kept + stale])
            delete_binds.clear()
            parser._replace_readings(HeartRate, [{"timestamp": t, "bpm": 61, "source": "new"} for t in kept])

        with engine.connect() as conn:
            rows = conn.exec_driver_sql("SELECT timestamp, bpm, source FROM heart_rate ORDER BY timestamp").all()
    finally:
        engine.dispose()

    assert len(rows) == len(kept) and {(r[1], r[2]) for r in rows} == {(61, "new")}
    assert [r[0] for r in rows] == [sql_datetime(t) for t in kept]
    assert len(delete_binds) == math.ceil(len(kept) / IngestionBase._DELETE_SLICE)  # one DELETE per slice
    assert max(delete_binds) == IngestionBase._DELETE_SLICE + 2 <= SQLITE_DEFAULT_MAX_VARIABLES


# --- 3. The first verdict that applies wins ---

def test_copy_over_30_days_old_and_older_than_the_last_import_is_expired(retry):
    made = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    (retry.data / "import_state.json").write_text(json.dumps({"last_completed_ms": made + HOUR_MS}))

    retry.clock.advance(hours=2)  # only older than the last completed import
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    retry.clock.advance(days=31)  # and now also made more than 30 days ago: "expired" comes first
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "expired"
    assert [c["verdict"] for c in retry.sync.import_retry_copies(retry.clock())] == ["expired"]
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] is None


# --- 5. A failed stress commit fails the import ---

def _stress_export() -> bytes:
    files = {
        "timezone.csv": "timestamp;identifier;offset\n2026-01-01T00:00:00+00:00;Etc/GMT+5;-18000\n",
        "heartrate.csv": "timestamp;bpm;source\n2026-03-01T12:00:00+00:00;61;awake\n"
                         "2026-03-01T12:05:00+00:00;62;awake\n",
        "daytimestress.csv": "timestamp;stress_value;recovery_value\n2026-03-01T15:00:00+00:00;40;5\n"
                             "2026-03-02T15:00:00+00:00;55;0\n",
    }
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, body in files.items():
            z.writestr(zipfile.ZipInfo(f"oura_export/{name}", (2026, 1, 1, 0, 0, 0)), body)
    return buf.getvalue()


def _stress_rows() -> list:
    from backend.src.ring import db

    conn = db.connect()
    try:
        return conn.execute("SELECT day, stress FROM activity ORDER BY day").fetchall()
    finally:
        conn.close()


def test_commit_error_in_process_stress_fails_the_import_and_keeps_the_copy(guard_env, tmp_path, monkeypatch):
    """
    "database is locked" at process_stress's commit: the file fails like any other, ingest_export raises,
    the retry copy stays and no completed import is recorded. Before the fix the error was only logged, the
    import counted as completed and the copy was removed.
    """
    from backend.src import sync
    from backend.src.ingestion.manager import ExportImportError
    from backend.src.ingestion.processors.activity import ActivityProcessor

    real = ActivityProcessor.process_stress
    failed_commits = []

    def with_failing_commit(self, df):
        session = self.session

        def commit():
            failed_commits.append(1)
            raise guards.locked_error()

        session.commit = commit  # this call only: the instance attribute is removed below
        try:
            return real(self, df)
        finally:
            del session.commit

    data = _stress_export()
    path = tmp_path / "export.zip"
    path.write_bytes(data)
    sha = guards.sha_of(data)
    with monkeypatch.context() as patch:
        patch.setattr(ActivityProcessor, "process_stress", with_failing_commit)
        with pytest.raises(ExportImportError, match="daytimestress.csv"):
            sync.ingest_export(str(path))
    assert failed_commits == [1]
    assert [p.name for p in guards._retry_dir(guard_env.data_dir).iterdir()] == [f"{sha}.zip"]
    assert sync.import_retry_last_completed_ms() is None
    assert sync.import_retry_status(sync._now_ms())["retryable_sha256"] == sha
    assert _stress_rows() == []  # rolled back
    assert len(guards.dump("heart_rate")) == 2  # the other files were imported
    report = json.loads((Path(guard_env.data_dir) / "last_import_report.json").read_text())
    assert {f["name"]: f["status"] for f in report["files"]}["daytimestress.csv"] == "failed"

    sync.ingest_export(str(guards._retry_dir(guard_env.data_dir) / f"{sha}.zip"))  # the retry completes
    assert [day for day, _stress in _stress_rows()] == ["2026-03-01", "2026-03-02"]
    assert list(guards._retry_dir(guard_env.data_dir).iterdir()) == []


# --- 6. State file first, then the copies; the expiry pass removes what is left ---

_KILLED_BETWEEN = """
import os, sys
from backend.src import sync
from backend.src.ingestion import OuraParser

source, now_ms, first, then = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
OuraParser.parse_zip = lambda self, zip_path, work_dir=None: None  # the import completes
sync._now_ms = lambda: now_ms
real_unlink = os.unlink

def unlink(path, *args, **kwargs):
    # Killed after the copy `then` is removed and before `first` is.
    if os.path.basename(os.fspath(path)) == first:
        other = os.path.join(os.path.dirname(os.fspath(path)), then)
        if os.path.exists(other):
            real_unlink(other)
        os._exit(9)
    return real_unlink(path, *args, **kwargs)

os.unlink = os.remove = unlink
sync.ingest_export(source)
os._exit(0)
"""


def test_vector_kill_between_state_and_removal_leaves_no_advice_for_the_older_copy(retry):
    """
    Amendment 16 D-1, case 1: export A fails at t; export B completes at t + 1 h and the process is killed
    after B's copy is removed and before A's. The state is written first, so A is older than the last import
    and nothing is advised; the next expiry pass removes it.
    """
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    source = retry.make("b.zip", B)
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(retry.data), "PYTHONPATH": str(guards.REPO_ROOT)}
    result = subprocess.run([sys.executable, "-c", _KILLED_BETWEEN, source, str(t + HOUR_MS), f"{SHA_A}.zip",
                             f"{SHA_B}.zip"], env=env, cwd=str(guards.REPO_ROOT), capture_output=True, timeout=120)
    assert result.returncode == 9, result.stderr.decode()[-2000:]

    assert retry.names() == [f"{SHA_A}.zip"]  # B's copy went, A's is left
    retry.clock.advance(hours=1, minutes=1)
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    assert retry.sync.import_retry_status(retry.clock()) == {"count": 1, "oldest_age_s": 3660, "retryable_sha256": None}
    assert retry.sync.import_retry_last_completed_ms() == t + HOUR_MS

    class Config:
        def get_config(self):
            return {"state": "idle"}

    retry.sync.SyncService(automator=object(), config=Config()).recover_after_restart()  # service start
    assert retry.names() == []
    assert retry.sync.import_retry_status(retry.clock()) == guards.ADVICE_NONE


def test_a_copy_that_cannot_be_removed_does_not_fail_the_import(retry, monkeypatch):
    """Amendment 16 D-1, case 2: one removal raises PermissionError; the import returns and the state is written."""
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    real_unlink = os.unlink

    def refuse_a(path, *args, **kwargs):
        if os.path.basename(os.fspath(path)) == f"{SHA_A}.zip":
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_unlink(path, *args, **kwargs)

    retry.clock.advance(hours=1)
    with monkeypatch.context() as patch:
        patch.setattr(os, "unlink", refuse_a)
        patch.setattr(os, "remove", refuse_a)
        retry.sync.ingest_export(retry.make("b.zip", B))  # completes, no exception
    assert retry.names() == [f"{SHA_A}.zip"]  # B's own copy went
    assert retry.sync.import_retry_last_completed_ms() == t + HOUR_MS
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] is None

    retry.fail(retry.make("c.zip", C))  # the next import's expiry pass removes A; C's copy is kept
    assert retry.names() == [f"{SHA_C}.zip"]


def test_a_retry_directory_that_cannot_be_listed_does_not_fail_the_import(retry):
    retry.dir.write_text("a file where the directory should be")
    retry.sync.ingest_export(retry.make("a.zip", A), keep_on_failure=False)  # completes, no exception
    assert retry.sync.import_retry_last_completed_ms() == retry.clock.ms
    assert retry.dir.read_text() == "a file where the directory should be"


def test_expiry_removes_copies_made_before_the_last_completed_import(retry):
    last = retry.clock.ms
    retry.dir.mkdir(mode=0o700)
    made = {SHA_A: last - 1, SHA_B: last, SHA_C: last - 1}  # C is the file an import was asked to read
    for sha, content in ((SHA_A, A), (SHA_B, B), (SHA_C, C)):
        copy = retry.dir / f"{sha}.zip"
        copy.write_bytes(content)
        os.utime(copy, ns=(made[sha] * 1_000_000,) * 2)

    retry.sync.expire_import_retry(retry.clock())  # no completed import recorded: nothing is old
    assert retry.names() == sorted(f"{sha}.zip" for sha in made)

    (retry.data / "import_state.json").write_text(json.dumps({"last_completed_ms": last}))
    retry.clock.advance(seconds=5)
    retry.sync.expire_import_retry(retry.clock(), keep=str(retry.dir / f"{SHA_C}.zip"))
    assert retry.names() == sorted([f"{SHA_B}.zip", f"{SHA_C}.zip"])  # made at the very millisecond: not before
    retry.sync.expire_import_retry(retry.clock())
    assert retry.names() == [f"{SHA_B}.zip"]
