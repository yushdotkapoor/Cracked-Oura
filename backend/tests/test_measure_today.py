"""
`cli app measure-today` (backend/src/devtools/measure_today.py): it prints sizes, counts and times only, changes
nothing in the data directory, and takes no lock. Each test runs the command in its own process, on a copy of one
scratch data directory made from the synthetic export.
"""

import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
COMMAND = [sys.executable, "-m", "backend.src.cli", "app", "measure-today"]

SEED = """
import sys
from datetime import date
from backend.src.devtools.synthetic_export import seed_data_dir
seed_data_dir(sys.argv[1], days=240, end=date(2026, 11, 30))
from backend.src.ring import role
role.write_role("scratch")  # so that the route reads the ring's freshness too
"""
# Planted in every row, so every measured body holds them.
PLANTED = (
    "UPDATE activity SET steps = 48613",
    "UPDATE sleep_session SET average_hrv = 91.37",
    "UPDATE workout SET activity = 'zzleaksport', calories = 7391",
)
IN_BODIES = ("48,613", "48613", "91.37", "Zzleaksport", "7391")

# The command with its calls recorded: what it prints is unchanged, the record goes to the file argv[1].
RECORDED = """
import json, sqlite3, sys
opened, bodies, builds, keys = [], [], [], []
real_connect = sqlite3.connect
def connect(target, *args, **kwargs):
    opened.append(str(target))
    return real_connect(target, *args, **kwargs)
sqlite3.connect = connect
from backend.src import cli
from backend.src.devtools import measure_today
real_call = measure_today._call
def call(day):
    from backend.src.insights import data
    if not builds:
        real_init = data.Snapshot.__init__
        def init(self, signature):
            builds[-1] += 1
            real_init(self, signature)
        data.Snapshot.__init__ = init
    builds.append(0)
    out = real_call(day)
    bodies.append(out[1].decode())
    return out
measure_today._call = call
code = cli.main(["app", "measure-today"])
from sqlalchemy import text
from backend.src import database
from backend.src.ring import db
refused = 0
try:
    with database.engine.begin() as conn:
        conn.execute(text("DELETE FROM sleep"))
except Exception as e:
    refused += "readonly" in str(e)
try:
    db.connect().execute("DELETE FROM sleep")
except Exception as e:
    refused += "readonly" in str(e)
with open(sys.argv[1], "w") as f:
    json.dump({"opened": opened, "bodies": bodies, "builds": builds, "refused": refused}, f)
sys.exit(code)
"""


def _run(data_dir, *command):
    env = dict(
        os.environ, CRACKED_OURA_DATA_DIR=str(data_dir), PYTHONPATH=str(REPO_ROOT)
    )
    return subprocess.run(
        command or COMMAND,
        cwd=REPO_ROOT,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=120,
    )


def _state(directory: Path) -> dict:
    """Size, times, mode and hash of the directory and of every file in it."""
    out = {}
    for path in [directory, *sorted(directory.rglob("*"))]:
        st = path.stat()
        digest = (
            hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None
        )
        out[str(path)] = (
            st.st_size,
            st.st_mtime_ns,
            st.st_ctime_ns,
            st.st_mode,
            digest,
        )
    return out


@pytest.fixture(scope="module")
def seeded(tmp_path_factory):
    directory = tmp_path_factory.mktemp("measure") / "data"
    made = _run(directory, sys.executable, "-c", SEED, str(directory))
    assert made.returncode == 0, made.stderr
    conn = sqlite3.connect(directory / "oura_database.db")
    for statement in PLANTED:
        conn.execute(statement)
    conn.commit()
    conn.close()
    return directory


@pytest.fixture
def data_dir(seeded, tmp_path):
    copy = tmp_path / "data"
    shutil.copytree(seeded, copy)
    # Modes the backend would narrow on a normal start: the command must leave them alone.
    copy.chmod(0o755)
    (copy / "oura_database.db").chmod(0o644)
    return copy


def test_it_prints_only_sizes_counts_and_times_and_changes_nothing(data_dir, tmp_path):
    before = _state(data_dir)
    record = tmp_path / "record.json"
    done = _run(data_dir, sys.executable, "-c", RECORDED, str(record))
    assert done.returncode == 0, done.stderr
    assert _state(data_dir) == before
    assert done.stderr == ""

    seen = json.loads(record.read_text())
    assert len(seen["bodies"]) == 4 * 5  # four days, five calls each
    assert seen["builds"] == [1, 0, 0, 0, 1] * 4  # cold and new write rebuild, warm not
    assert seen["refused"] == 2  # both ways to the database are read-only
    assert seen["opened"]
    for target in seen["opened"]:
        assert target.startswith("file://") and "mode=ro&immutable=1" in target

    # Every line has one fixed form, and the sizes and counts are those of the bodies.
    version, header, *rows = done.stdout.splitlines()
    assert re.fullmatch(r"Python [\w.+]+, pandas [\w.+]+", version)
    assert re.fullmatch(r"[A-Z0-9_ ]+", header)
    label = r" *(latest|\d{4}-\d\d-\d\d)"
    assert len(rows) == 4
    for n, row in enumerate(rows):
        assert re.fullmatch(label + r"( +\d+){8}", row), row
        body = json.loads(seen["bodies"][5 * n])
        tiles = next(s["items"] for s in body["sections"] if s["kind"] == "tiles")
        day, size, sections, tile_count = row.split()[:4]
        assert day in ("latest", body["day"])
        assert int(size) == len(seen["bodies"][5 * n].encode())
        assert (int(sections), int(tile_count)) == (len(body["sections"]), len(tiles))

    # The planted values are in the bodies, and neither they nor any text of a body is printed.
    for value in IN_BODIES:
        assert any(value in body for body in seen["bodies"]), value
        assert value not in done.stdout
    for body in map(json.loads, seen["bodies"]):
        for section in body["sections"]:
            assert section["fallback"] not in done.stdout


def test_it_runs_while_a_writer_holds_the_exclusive_lock(data_dir):
    """It takes no lock: with one it would wait for this writer, and a writer would wait for it."""
    writer = sqlite3.connect(data_dir / "oura_database.db", isolation_level=None)
    try:
        writer.execute("BEGIN EXCLUSIVE")
        before = _state(data_dir)
        done = _run(data_dir)
        assert done.returncode == 0, done.stderr
        assert _state(data_dir) == before
        writer.execute("ROLLBACK")
    finally:
        writer.close()


# The command, with its first measurement started inside an open read of the command's own engine: while
# that read is open the file argv[1] exists, and the read stays open until the file argv[2] exists.
MID_READ = """
import sys, time
from pathlib import Path
from backend.src import cli
from backend.src.devtools import measure_today
reading, wrote = Path(sys.argv[1]), Path(sys.argv[2])
real_measure = measure_today._measure
def measure(day):
    if not reading.exists():
        from backend.src import database
        conn = database.engine.raw_connection()
        rows = conn.cursor().execute("SELECT id FROM workout")
        rows.fetchone()  # more rows follow, so the statement and any lock it took stay open
        reading.touch()
        deadline = time.monotonic() + 60
        while not wrote.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        rows.close()
        conn.close()
    return real_measure(day)
measure_today._measure = measure
sys.exit(cli.main(["app", "measure-today"]))
"""


def test_a_concurrent_writer_never_waits_and_the_change_is_reported(data_dir, tmp_path):
    """
    A writer with no busy timeout commits while the command has a read open (by the handshake in MID_READ, not
    by luck of timing), and keeps committing through the rest of the run: none of its commits fails.
    """
    reading, wrote = tmp_path / "reading", tmp_path / "wrote"
    stop, mid_read, errors = threading.Event(), [], []

    def write():
        conn = sqlite3.connect(
            data_dir / "oura_database.db", timeout=0, isolation_level=None
        )
        while not stop.is_set():
            probe = reading.exists() and not wrote.exists()
            try:
                conn.execute("UPDATE workout SET calories = calories + 1")
                mid_read.append(probe)
            except sqlite3.Error as e:
                errors.append(str(e))
            if probe:
                wrote.touch()
            stop.wait(0.002)
        conn.close()

    thread = threading.Thread(target=write)
    thread.start()
    try:
        done = _run(data_dir, sys.executable, "-c", MID_READ, str(reading), str(wrote))
    finally:
        stop.set()
        thread.join()
    assert errors == [] and any(mid_read)
    assert done.returncode == 1 and "the database changed" in done.stderr


def test_a_wal_database_is_left_alone(data_dir):
    """No checkpoint, and -wal and -shm keep their bytes."""
    conn = sqlite3.connect(data_dir / "oura_database.db", isolation_level=None)
    try:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("UPDATE workout SET calories = 1")
        before = _state(data_dir)
        assert before[str(data_dir / "oura_database.db-wal")][0] > 0
        done = _run(data_dir)
        assert done.returncode == 0, done.stderr
        assert "-wal" in done.stderr
        assert _state(data_dir) == before
    finally:
        conn.close()


@pytest.mark.parametrize(
    "kind", ["missing", "empty", "not-sqlite", "a-file", "other-sqlite", "some-tables"]
)
def test_it_refuses_what_is_not_a_data_directory(tmp_path, kind):
    target = tmp_path / "target"
    if kind == "a-file":
        target.write_text("x")
    elif kind != "missing":
        target.mkdir(mode=0o755)
    if kind == "not-sqlite":
        (target / "oura_database.db").write_text("not a database")
    if kind in ("other-sqlite", "some-tables"):
        conn = sqlite3.connect(target / "oura_database.db")
        tables = ["notes"] if kind == "other-sqlite" else ["sleep", "workout"]
        for table in tables:
            conn.execute(f"CREATE TABLE {table} (id TEXT, day DATE)")
        conn.commit()
        conn.close()
    before = _state(tmp_path)
    done = _run(target)
    assert done.returncode == 1 and done.stdout == ""
    assert "not a Cracked Oura data directory" in done.stderr
    assert _state(tmp_path) == before


# --- failures: no health value, and advice that is true --------------------------------------------

SECRET = "48613.77"
# The command after the code in argv[1] has stubbed something; `boom` raises with a planted number.
STUBBED = """
import os, sys
from backend.src import cli, paths
from backend.src.devtools import measure_today
def boom(*args, **kwargs):
    raise ValueError("planted 48613.77")
exec(sys.argv[1])
sys.exit(cli.main(["app", "measure-today"]))
"""
AGAIN = "or a write was in progress; run it again."
# Fails at the nth call of data._db_signature that run() makes itself (the snapshot's own calls pass).
SIGNATURE = """
paths.READ_ONLY = True
from backend.src.insights import data
real, seen = data._db_signature, []
def signature():
    if sys._getframe(1).f_globals["__name__"] == measure_today.__name__:
        seen.append(1)
        if len(seen) >= {n}:
            boom()
    return real()
data._db_signature = signature
"""


def _fail(data_dir, stub):
    done = _run(data_dir, sys.executable, "-c", STUBBED, stub)
    assert done.returncode == 1
    for text in (done.stdout, done.stderr):
        assert SECRET not in text and "Traceback" not in text
    return done


@pytest.mark.parametrize(
    "stub",
    [
        "measure_today._check_data_dir = boom",
        "measure_today._call = boom",
        "measure_today._measure = boom",
        "measure_today._earlier_days = boom",
        "measure_today.platform.python_version = boom",
        SIGNATURE.format(n=1),
        SIGNATURE.format(n=2),
    ],
    ids=["check", "call", "measure", "days", "version", "signature", "last-signature"],
)
def test_an_unexpected_failure_prints_its_class_only(data_dir, stub):
    done = _fail(data_dir, stub)
    assert done.stderr == f"Error: the measurement failed (ValueError), {AGAIN}\n"


def test_a_failed_today_screen_prints_no_body_and_names_the_log_line(data_dir):
    """The first call succeeds, so a whole body of health values is at hand when the second one fails."""
    done = _fail(
        data_dir,
        "from backend.src import app_view\n"
        "real, calls = app_view.today, []\n"
        "def today(day, ring):\n"
        "    calls.append(1)\n"
        "    return real(day, ring) if len(calls) == 1 else boom()\n"
        "paths.READ_ONLY = True\n"
        "app_view.today = today\n",
    )
    *logged, last = done.stderr.splitlines()
    assert logged[0].endswith("The Today screen failed (ValueError).")
    assert last == (
        "Error: the Today screen failed on this data (the log line above says where), "
        + AGAIN
    )
    for value in IN_BODIES:
        assert value not in done.stdout + done.stderr


@pytest.mark.parametrize(
    "day, status, stderr",
    [
        ("latest", 400, f"the Today screen refused a day (HTTP 400), {AGAIN}"),
        ("latest", 404, "there is no data in this database yet."),
        ("2026-11-29", 404, f"the Today screen refused a day (HTTP 404), {AGAIN}"),
    ],
)
def test_a_refused_day_claims_no_log_line(data_dir, day, status, stderr):
    done = _fail(
        data_dir,
        "real = measure_today._call\n"
        f"measure_today._call = lambda day: ({status}, b'{SECRET}', 1.0) if day == {day!r} else real(day)\n",
    )
    assert done.stderr == f"Error: {stderr}\n"


def test_a_failure_after_a_write_is_reported_as_a_change(data_dir):
    done = _fail(
        data_dir,
        "def days(latest):\n"
        "    os.utime(paths.get_user_data_dir() / 'oura_database.db', (1, 1))\n"
        "    boom()\n"
        "measure_today._earlier_days = days\n",
    )
    assert "the database changed during the measurement" in done.stderr
