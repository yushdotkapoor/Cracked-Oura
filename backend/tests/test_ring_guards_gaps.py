"""
WP4, the import guard: tests for behaviour that mutants showed the tests in test_ring_guards.py left open.

- base.py `_delete_stale` undoes its own transaction when the re-decode request fails after the DELETE ran;
  the parser's per-file rollback must not be the only thing that keeps the rows.
- base.py `_DELETE_SLICE` stays under SQLite's default limit of bound variables, checked by a real phase-2
  delete over more stamps than that limit at the real slice size.
- sync.py `_verdict`: the first verdict that applies wins ("expired" before "older_than_last_import").
- activity.py `process_stress` fails its file when its commit fails, as every other processor does.
- sync.py `_import_completed` writes the state first, with removal pending, removes the kept copies and then
  writes that nothing is pending; the expiry pass removes copies made before the last import only while removal
  is pending, tries each once and then writes that nothing is pending, and never raises (amendment 16 D-1 as
  changed by amendments 17 and 19 D-1). If the first state write fails, no copy is removed.
- sync.py `ingest_export`: a file that lies in import_retry/ gets no copy (amendment 19 D-1 rule 1), and a
  file that reads as not an export removes the retry copy only when that import made it (amendment 17 D-1
  rule 1): a kept copy retried, or the same bytes uploaded again, stay.
  `import_retry_status` gives `retryable_age_s` (amendment 16 Z S).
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
    real_parse_zip = OuraParser.parse_zip
    stub = guards.StubImport()
    monkeypatch.setattr(OuraParser, "parse_zip", stub)

    def make(name: str, content: bytes) -> str:
        path = tmp_path / name
        path.write_bytes(content)
        return str(path)

    def fail(path: str, error=None, **kwargs):
        stub.error = error or RuntimeError("the import failed")
        with pytest.raises(type(stub.error)):
            sync.ingest_export(path, **kwargs)
        stub.error = None

    def names() -> list:
        directory = data / "import_retry"
        return sorted(p.name for p in directory.iterdir()) if directory.is_dir() else []

    return SimpleNamespace(data=data, dir=data / "import_retry", clock=clock, stub=stub, make=make, fail=fail,
                           names=names, sync=sync, real_parse_zip=real_parse_zip)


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


# --- 6. The completed import and the kept copies (amendment 16 D-1, as changed by amendment 17 D-1) ---

def _state(retry):
    """import_state.json as written, or None when there is none."""
    path = retry.data / "import_state.json"
    return json.loads(path.read_text()) if path.exists() else None


def _service_start(retry) -> None:
    class Config:
        def get_config(self):
            return {"state": "idle"}

    retry.sync.SyncService(automator=object(), config=Config()).recover_after_restart()


def _killed_child(retry, script: str, *args) -> None:
    """Runs `script` in a child process on the retry data directory; it must end killed (exit code 9)."""
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(retry.data), "PYTHONPATH": str(guards.REPO_ROOT)}
    result = subprocess.run([sys.executable, "-c", script, *map(str, args)], env=env, cwd=str(guards.REPO_ROOT),
                            capture_output=True, timeout=120)
    assert result.returncode == 9, result.stderr.decode()[-2000:]


def _refuse_unlink(monkeypatch, name: str) -> None:
    """Every removal of the file called `name` raises PermissionError."""
    real_unlink = os.unlink

    def unlink(path, *args, **kwargs):
        if os.path.basename(os.fspath(path)) == name:
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_unlink(path, *args, **kwargs)

    monkeypatch.setattr(os, "unlink", unlink)
    monkeypatch.setattr(os, "remove", unlink)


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
    Amendment 16 D-1, case 1, with amendment 17 D-1 point 5: export A fails at t; export B completes at t + 1 h
    and the process is killed after B's copy is removed and before A's. The state is written first, with
    removal pending: until the restart A is refused as older than the last import and nothing is advised; the
    restart's expiry pass removes it, after which A is unknown and nothing is pending.
    """
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    _killed_child(retry, _KILLED_BETWEEN, retry.make("b.zip", B), t + HOUR_MS, f"{SHA_A}.zip", f"{SHA_B}.zip")

    assert retry.names() == [f"{SHA_A}.zip"]  # B's copy went, A's is left
    retry.clock.advance(hours=1, minutes=1)
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 1, "oldest_age_s": 3660, "retryable_sha256": None, "retryable_age_s": 3660}
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": True}

    _service_start(retry)
    assert retry.names() == []
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "unknown"
    assert retry.sync.import_retry_status(retry.clock()) == guards.ADVICE_NONE
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": False}


_KILLED_BEFORE_THE_SECOND_WRITE = """
import os, sys
from backend.src import sync
from backend.src.ingestion import OuraParser

source, now_ms = sys.argv[1], int(sys.argv[2])
OuraParser.parse_zip = lambda self, zip_path, work_dir=None: None  # the import completes
sync._now_ms = lambda: now_ms
real_replace, writes = os.replace, []

def replace(src, dst, *args, **kwargs):
    if os.path.basename(os.fspath(dst)) == "import_state.json":
        writes.append(dst)
        if len(writes) == 2:  # killed before the second state write lands
            os._exit(9)
    return real_replace(src, dst, *args, **kwargs)

os.replace = replace
sync.ingest_export(source)
os._exit(0)
"""


def test_a_kill_between_the_two_state_writes_leaves_removal_pending_and_the_next_pass_clears_it(retry):
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    _killed_child(retry, _KILLED_BEFORE_THE_SECOND_WRITE, retry.make("b.zip", B), t + HOUR_MS)
    assert retry.names() == []  # every removal succeeded
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": True}

    retry.clock.advance(hours=2)
    _service_start(retry)
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": False}
    assert retry.sync.import_retry_status(retry.clock()) == guards.ADVICE_NONE


def test_a_copy_that_cannot_be_removed_does_not_fail_the_import(retry, monkeypatch):
    """Amendment 16 D-1, case 2: one removal raises PermissionError; the import returns and the state is written."""
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(hours=1)
    with monkeypatch.context() as patch:
        _refuse_unlink(patch, f"{SHA_A}.zip")
        retry.sync.ingest_export(retry.make("b.zip", B))  # completes, no exception
    assert retry.names() == [f"{SHA_A}.zip"]  # B's own copy went
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": True}  # not every removal went
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] is None

    retry.fail(retry.make("c.zip", C))  # the next import's expiry pass removes A; C's copy is kept
    assert retry.names() == [f"{SHA_C}.zip"]
    assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": False}


def test_every_removal_failing_in_the_completion_and_in_the_pass_returns(retry, monkeypatch):
    """
    Amendment 17 D-1, its test, as amendment 19 D-1 changes it (V:53): no entry of import_retry/ can be
    removed (the directory is read-only) when the import completes and at the next service start. Both
    return; that pass tried the older copy once, so removal is no longer pending, and the older copy stays
    refused after it, also once the directory is fixed. It leaves after 30 days.
    """
    from backend.src.ingestion import OuraParser

    if os.geteuid() == 0:
        pytest.skip("root removes files from a read-only directory")
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(hours=1)

    def parse_then_lock(parser, zip_path, work_dir=None):  # the import commits after B's copy was made
        os.chmod(retry.dir, 0o500)

    monkeypatch.setattr(OuraParser, "parse_zip", parse_then_lock)
    try:
        retry.sync.ingest_export(retry.make("b.zip", B))  # returns
        assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])
        assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": True}
        assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
        _service_start(retry)  # returns
        assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])
        assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": False}
    finally:
        os.chmod(retry.dir, 0o700)
    _service_start(retry)
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])  # the older copy stays refused
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"
    # B's own copy was made at the very millisecond of the completed import, so it is not before it: it stays,
    # offered for a harmless retry (amendment 17, known limit V D-1).
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_B
    retry.clock.advance(days=31)
    _service_start(retry)
    assert retry.names() == []


def test_the_pass_tries_once_so_a_later_copy_made_before_the_last_import_stays(retry, monkeypatch):
    """
    Amendment 19 D-1 rule 2 (the design check's d1_attack3): neither the completion nor the next service
    start can remove the older copy A, and after that pass removal is no longer pending. The clock then steps
    back and export N fails, so N's copy is made before the last completed import. The next service start, with
    removal working again, keeps both: N, the newer export, is not deleted. Under amendment 17 the flag stayed
    true while A was left, and that pass removed N's copy.
    """
    t = retry.clock.ms
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(hours=1)
    with monkeypatch.context() as patch:
        _refuse_unlink(patch, f"{SHA_A}.zip")
        retry.sync.ingest_export(retry.make("b.zip", B))
        _service_start(retry)
        assert retry.names() == [f"{SHA_A}.zip"]
        assert _state(retry) == {"last_completed_ms": t + HOUR_MS, "removal_pending": False}
        retry.clock.advance(hours=-2)  # the clock steps back
        retry.fail(retry.make("n.zip", C))
    assert (retry.dir / f"{SHA_C}.zip").stat().st_mtime_ns // 1_000_000 < t + HOUR_MS
    _service_start(retry)
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_C}.zip"])
    for sha in (SHA_A, SHA_C):
        assert retry.sync.import_retry_verdict(sha, retry.clock()) == "older_than_last_import"


def test_a_copy_made_before_the_last_import_stays_while_no_removal_is_pending(retry):
    """
    Amendment 17 D-1 point 3 (a15:203's line holds again): a copy made 10 s before the last completed import,
    with no removal pending, survives a service start and a failed import. It is refused, and leaves after
    30 days. A state file without "removal_pending" (amendment 16) reads as nothing pending.
    """
    retry.sync.ingest_export(retry.make("b.zip", B))  # completes at `last`; its own copy went
    last = retry.clock.ms
    assert _state(retry) == {"last_completed_ms": last, "removal_pending": False}
    copy = retry.dir / f"{SHA_A}.zip"
    copy.write_bytes(A)
    os.utime(copy, ns=((last - 10_000) * 1_000_000,) * 2)
    retry.clock.advance(minutes=1)

    _service_start(retry)
    retry.fail(retry.make("c.zip", C))
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_C}.zip"])
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "older_than_last_import"

    (retry.data / "import_state.json").write_text(json.dumps({"last_completed_ms": last}))
    _service_start(retry)
    assert f"{SHA_A}.zip" in retry.names()

    retry.clock.advance(days=31)
    _service_start(retry)
    assert retry.names() == []  # both made more than 30 days ago


def test_expiry_removes_copies_made_before_the_last_import_only_while_removal_is_pending(retry):
    last = retry.clock.ms
    retry.dir.mkdir(mode=0o700)
    made = {SHA_A: last - 1, SHA_B: last, SHA_C: last - 1}  # C is the file an import was asked to read
    for sha, content in ((SHA_A, A), (SHA_B, B), (SHA_C, C)):
        copy = retry.dir / f"{sha}.zip"
        copy.write_bytes(content)
        os.utime(copy, ns=(made[sha] * 1_000_000,) * 2)
    every = sorted(f"{sha}.zip" for sha in made)

    retry.sync.expire_import_retry(retry.clock())  # no completed import recorded: nothing is old
    assert retry.names() == every
    for state in ({"last_completed_ms": last}, {"last_completed_ms": last, "removal_pending": False},
                  {"last_completed_ms": last, "removal_pending": "true"}, {"last_completed_ms": last,
                                                                           "removal_pending": 1}):
        (retry.data / "import_state.json").write_text(json.dumps(state))
        retry.sync.expire_import_retry(retry.clock())
        assert retry.names() == every, state  # only `true` itself means pending

    pending = {"last_completed_ms": last, "removal_pending": True}
    (retry.data / "import_state.json").write_text(json.dumps(pending))
    retry.clock.advance(seconds=5)
    retry.sync.expire_import_retry(retry.clock(), keep=str(retry.dir / f"{SHA_C}.zip"))
    assert retry.names() == sorted([f"{SHA_B}.zip", f"{SHA_C}.zip"])  # B made at the very millisecond: not before
    # Amendment 19 D-1 rule 2: the pass tried what it may remove once; removal is no longer pending.
    assert _state(retry) == {"last_completed_ms": last, "removal_pending": False}
    retry.sync.expire_import_retry(retry.clock())
    assert retry.names() == sorted([f"{SHA_B}.zip", f"{SHA_C}.zip"])  # C, made before, stays refused
    assert retry.sync.import_retry_verdict(SHA_C, retry.clock()) == "older_than_last_import"


def test_a_retry_directory_that_cannot_be_listed_does_not_fail_the_import(retry):
    retry.dir.write_text("a file where the directory should be")
    retry.sync.ingest_export(retry.make("a.zip", A), keep_on_failure=False)  # completes, no exception
    assert _state(retry) == {"last_completed_ms": retry.clock.ms, "removal_pending": True}
    _service_start(retry)  # returns
    assert retry.dir.read_text() == "a file where the directory should be"
    assert _state(retry)["removal_pending"] is True  # the pass could not list the directory: nothing was tried


def test_the_expiry_pass_never_raises(retry, monkeypatch):
    """Amendment 17 D-1 point 4: whatever goes wrong inside the pass is logged; a service start and an import go on."""
    retry.fail(retry.make("a.zip", A))

    def broken():
        raise RuntimeError("unexpected")

    with monkeypatch.context() as patch:
        patch.setattr(retry.sync, "_retry_copies", broken)
        retry.sync.expire_import_retry(retry.clock())  # returns
        _service_start(retry)  # returns
        retry.sync.ingest_export(retry.make("b.zip", B))  # and the import completes
    assert retry.stub.paths[-1].endswith("b.zip")
    assert _state(retry) == {"last_completed_ms": retry.clock.ms, "removal_pending": False}
    assert retry.names() == []


# --- Order 2 (2): the first state write fails ---

def test_a_failed_first_state_write_removes_no_copy_so_the_older_copy_is_never_advised(retry, monkeypatch):
    """
    Double fault: import_state.json cannot be written (its temporary path is a directory: EISDIR) and the
    older copy cannot be removed. No copy is removed: the import's own copy, the newest, stays the one advised
    (retrying it repeats what was just imported) and the older copy is superseded, never advised.
    """
    retry.fail(retry.make("a.zip", A))
    (retry.data / "import_state.json.tmp").mkdir()
    retry.clock.advance(hours=1)
    with monkeypatch.context() as patch:
        _refuse_unlink(patch, f"{SHA_A}.zip")
        retry.sync.ingest_export(retry.make("b.zip", B))  # the import itself completed: no exception
    assert _state(retry) is None
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])
    for _ in range(2):  # and after a service start
        assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "superseded"
        assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_B
        _service_start(retry)


def test_a_failed_state_write_then_a_retry_of_b_with_the_write_working(guard_env, tmp_path, monkeypatch):
    """
    Amendment 18 D-1 (b), its WP4 test, with real imports: export A fails; export B commits and the state
    write raises OSError (its temporary path is a directory). The import returns; there is no state file;
    both copies are kept; A is superseded and the status advises B. Retrying B's kept copy with the write
    working imports it again: the readings are unchanged, last_completed_ms is set and the directory is empty.
    """
    from backend.src import sync
    from backend.src.ingestion.manager import ExportImportError

    first, second = guards.export_1(), guards.export_2()
    sha_1, sha_2 = guards.sha_of(first.data()), guards.sha_of(second.data())
    data = Path(guard_env.data_dir)
    directory = guards._retry_dir(data)
    with monkeypatch.context() as patch:
        guards.FailAt(patch, "_upsert", 1)
        with pytest.raises(ExportImportError):
            guards.run_import(tmp_path, first, name="first.zip")
    blocker = data / "import_state.json.tmp"
    blocker.mkdir()
    try:
        guards.run_import(tmp_path, second, name="second.zip")  # returns: its data is committed
        readings = guards.dump_all()
        assert readings == second.expected()
        assert not (data / "import_state.json").exists()
        assert sorted(p.name for p in directory.iterdir()) == sorted([f"{sha_1}.zip", f"{sha_2}.zip"])
        assert sync.import_retry_verdict(sha_1, sync._now_ms()) == "superseded"
        assert sync.import_retry_status(sync._now_ms())["retryable_sha256"] == sha_2
    finally:
        blocker.rmdir()

    before = sync._now_ms()
    sync.ingest_export(str(directory / f"{sha_2}.zip"))
    assert guards.dump_all() == readings
    assert before <= sync.import_retry_last_completed_ms() <= sync._now_ms()
    assert list(directory.iterdir()) == []


# --- Amendment 17 D-1 rule 1 and amendment 19 D-1 rule 1: a kept copy retried gets no copy; an import that
# reads as not an export removes only a copy it made ---

_DIES_BEFORE_THE_STATE = """
import os, sys
from backend.src import sync
from backend.src.ingestion import OuraParser

source, now_ms = sys.argv[1], int(sys.argv[2])
OuraParser.parse_zip = lambda self, zip_path, work_dir=None: None  # the export commits
sync._now_ms = lambda: now_ms
sync._import_completed = lambda now_ms: os._exit(9)  # and the process dies before the state file is written
sync.ingest_export(source)
os._exit(0)
"""


def test_vector_seed_19494_an_invalid_retry_of_a_kept_copy_removes_nothing(retry):
    """
    Amendment 16's remaining loss (seed 19494): export 1 fails and is kept; export 2 commits and the process
    dies before the state file; the retry of export 2's kept copy reads as not an export. It removes nothing,
    so export 1 is never advised and never retried over export 2.
    """
    from backend.src.ingestion.manager import InvalidExportError

    t = retry.clock.ms
    retry.fail(retry.make("e1.zip", A))
    _killed_child(retry, _DIES_BEFORE_THE_STATE, retry.make("e2.zip", B), t + HOUR_MS)
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"]) and _state(retry) is None
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_B

    retry.clock.advance(hours=2)
    copy = str(retry.dir / f"{SHA_B}.zip")
    retry.fail(copy, error=InvalidExportError("not an export"))
    assert retry.stub.paths[-1] == copy
    assert retry.names() == sorted([f"{SHA_A}.zip", f"{SHA_B}.zip"])
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "superseded"
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_B


def _files(retry) -> dict:
    """Every file in import_retry/: name -> (content, mtime in ns)."""
    if not retry.dir.is_dir():
        return {}
    return {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in sorted(retry.dir.iterdir())}


def test_a_kept_copy_that_fails_again_places_no_copy_and_removes_nothing(retry, monkeypatch):
    """
    Amendment 19 D-1 rule 1, its first test: the parser (a stub) raises for an unchanged kept copy, as not an
    export and as any other failure. No copy is placed and nothing is removed: the same files are there while
    it parses and afterwards, and the copy stays the one advised.
    """
    from backend.src.ingestion import OuraParser
    from backend.src.ingestion.manager import InvalidExportError

    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(hours=1)
    retry.fail(retry.make("b.zip", B))
    before, seen = _files(retry), []
    retry.clock.advance(hours=1)
    for error in (InvalidExportError("not an export"), RuntimeError("the import failed")):
        def parse(parser, zip_path, work_dir=None):
            seen.append(_files(retry))
            raise error

        monkeypatch.setattr(OuraParser, "parse_zip", parse)
        with pytest.raises(type(error)):
            retry.sync.ingest_export(str(retry.dir / f"{SHA_B}.zip"))
        assert seen[-1] == before  # no copy placed before the parse
        assert _files(retry) == before
    assert len(seen) == 2
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "superseded"
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_B


def test_a_damaged_kept_copy_retried_leaves_the_same_files(retry, monkeypatch):
    """
    Amendment 19 D-1 rule 1, its second test: the newest kept copy has its first bytes overwritten and is
    retried, through the real parser (it reads as not an export) and then failing otherwise. No copy of the
    damaged bytes is placed: the same files are there while it parses and afterwards; the damaged copy stays
    the one advised and the older copy superseded (the rule's cost: until the damaged copy expires). Under
    amendment 17 each retry placed a third copy, under the damaged bytes' own hash, and the second left it,
    advised (the design check's d1_attack case 1).
    """
    from backend.src.ingestion import OuraParser
    from backend.src.ingestion.manager import InvalidExportError

    e2 = guards.export_2().data()
    sha_e2 = guards.sha_of(e2)
    retry.fail(retry.make("e1.zip", A))
    retry.clock.advance(hours=1)
    retry.fail(retry.make("e2.zip", e2))
    copy = retry.dir / f"{sha_e2}.zip"
    made = copy.stat().st_mtime_ns
    with open(copy, "r+b") as f:
        f.write(b"\0" * 64)
    os.utime(copy, ns=(made, made))  # the copy's age is its mtime: the damage does not make it older than e1's
    before, seen = _files(retry), []
    assert before[f"{sha_e2}.zip"][0] != e2

    def real_parse(parser, zip_path, work_dir=None):
        seen.append(_files(retry))
        return retry.real_parse_zip(parser, zip_path, work_dir=work_dir)

    def fail_otherwise(parser, zip_path, work_dir=None):
        seen.append(_files(retry))
        raise RuntimeError("the import failed")

    retry.clock.advance(hours=1)
    monkeypatch.setattr(OuraParser, "parse_zip", real_parse)
    with pytest.raises(InvalidExportError):
        retry.sync.ingest_export(str(copy), work_dir=str(retry.data))
    monkeypatch.setattr(OuraParser, "parse_zip", fail_otherwise)
    with pytest.raises(RuntimeError):
        retry.sync.ingest_export(str(copy), work_dir=str(retry.data))
    assert seen == [before, before]  # no copy placed before either parse
    assert _files(retry) == before
    assert retry.sync.import_retry_verdict(SHA_A, retry.clock()) == "superseded"
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == sha_e2


def test_the_same_bytes_uploaded_again_that_read_as_not_an_export_leave_the_kept_copy(retry):
    """
    Amendment 17 D-1 rule 1, the re-upload: export A fails and is kept. The same bytes, uploaded again from
    outside import_retry/, read as not an export; that import found A's copy already kept and did not make it,
    so the copy stays, untouched and still the one advised. So it does after an import that keeps no copy.
    An upload of other bytes that is not an export still leaves no copy of its own.
    """
    from backend.src.ingestion.manager import InvalidExportError

    retry.fail(retry.make("a.zip", A))
    copy = retry.dir / f"{SHA_A}.zip"
    before = (copy.stat().st_mtime_ns, copy.stat().st_mode)
    retry.clock.advance(hours=1)
    retry.fail(retry.make("a-again.zip", A), error=InvalidExportError("not an export"))
    retry.fail(retry.make("a-third.zip", A), error=InvalidExportError("not an export"), keep_on_failure=False)
    assert retry.names() == [f"{SHA_A}.zip"]
    assert (copy.read_bytes(), copy.stat().st_mtime_ns, copy.stat().st_mode) == (A, *before)
    assert retry.sync.import_retry_status(retry.clock())["retryable_sha256"] == SHA_A

    retry.fail(retry.make("b.zip", B), error=InvalidExportError("not an export"))
    assert retry.names() == [f"{SHA_A}.zip"]


# --- retryable_age_s (amendment 16 Z S) ---

def test_status_gives_the_age_of_the_newest_kept_copy(retry):
    assert retry.sync.import_retry_status(retry.clock())["retryable_age_s"] is None
    retry.fail(retry.make("a.zip", A))
    retry.clock.advance(days=2, seconds=5)
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 1, "oldest_age_s": 2 * 86400 + 5, "retryable_sha256": SHA_A, "retryable_age_s": 2 * 86400 + 5}
    retry.fail(retry.make("b.zip", B))
    retry.clock.advance(hours=1)
    assert retry.sync.import_retry_status(retry.clock()) == {
        "count": 2, "oldest_age_s": 2 * 86400 + 5 + 3600, "retryable_sha256": SHA_B, "retryable_age_s": 3600}
    retry.clock.advance(milliseconds=-3_600_500)  # a clock behind the newest copy gives 0, never a negative age
    assert retry.sync.import_retry_status(retry.clock())["retryable_age_s"] == 0
