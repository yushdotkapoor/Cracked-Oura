"""
The commands WP2b adds to backend/src/cli.py and the two routes `cli import-retry` calls.

- `ring authorise`, `set-cutover`, `end-ownership`, `redecode` and `status` (design v3 A4, B1, C, D2; amendment 1
  A4-1, C-1, D2-3, I1-1 WP2b; amendment 3 C3-A4, C3-D2; amendment 10 F-4, N16-2; amendment 14 A-4, F-6, P-2;
  amendment 15 A-4, D-1 point 7; amendments 16 and 17 S). They run in this process against the test database,
  with the store's clock patched.
- `GET` and `POST /api/ingest/retry` (amendment 15 D-1 point 6; amendment 18 W D-1 point 6), through the real
  app and its AuthMiddleware.
- `cli import-retry`, against the real app served by uvicorn in a thread on an ephemeral 127.0.0.1 port.

For the retry copies the import itself is a stub (OuraParser.parse_zip) and the files live in a scratch data
directory (sync.py reads CRACKED_OURA_DATA_DIR on every call). Serials, keys, readings and exports are invented.

The key of design C's shared vector (4431967d...) is test data from open_oura, https://github.com/Th0rgal/open_oura
at commit e57c43c, crates/oura-link/src/client.rs:943, used under its licence:

    MIT License

    Copyright (c) 2026 Thomas Marchand

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.
"""
import builtins
import errno
import hashlib
import http.server
import io
import json
import os
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import types
from datetime import datetime, timedelta
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from backend.src import cli
from backend.src.api import auth
from backend.src.api import routes as api_routes
from backend.src.ring import db, devices, keys, service, store

from conftest import TEST_TOKEN
from test_ring_store import (CREATED, DAY, HOUR, NEW_YORK, NOW, OTHER, SERIAL, authorise, ingest, ms, one, rec,
                             register, rows, snapshot, tx)

REPO_ROOT = Path(__file__).resolve().parents[2]
CUTOVER = ms(2027, 1, 6, 12)                      # 07:00 in New York
FAILED = json.dumps({"2027-01-08": {"fails": 2, "next_try_at_ms": 1, "error": "ValueError"}})
PASSWORD = "made-up dashboard passphrase 5521"
EVIL_ORIGIN = "https://evil.example"
CERT = "0123456789abcdef0123456789abcdef01234567"
RETRY = "/api/ingest/retry"


# --- the owner at the prompts ----------------------------------------------------------------------

def _assert_no_write_transaction() -> None:
    """No connection holds the database's write reservation (no transaction is open while the owner types)."""
    from backend.src import database

    conn = sqlite3.connect(database.DB_PATH, timeout=0, isolation_level=None)
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("ROLLBACK")
    finally:
        conn.close()


class Owner:
    """
    Stands in for stdin. At each line asked for it records what the command printed before asking, checks that
    no write transaction is open, and runs `on_prompt` (to change something while the owner types).
    """

    def __init__(self, capsys, lines, on_prompt=None):
        self.capsys, self.lines, self.on_prompt = capsys, list(lines), on_prompt
        self.out, self.err, self.before_prompts = "", "", []

    def isatty(self):
        return False

    def readline(self, *args):
        out, err = self.capsys.readouterr()
        self.out, self.err = self.out + out, self.err + err
        self.before_prompts.append(self.out)
        _assert_no_write_transaction()
        if self.on_prompt is not None:
            self.on_prompt()
        assert self.lines, "unexpected prompt"
        line = self.lines.pop(0)
        return "" if line is None else line + "\n"  # None: end of input


def run(capsys, monkeypatch, *argv, lines=(), on_prompt=None):
    owner = Owner(capsys, lines, on_prompt)
    monkeypatch.setattr(sys, "stdin", owner)
    code = cli.main(list(argv))
    out, err = capsys.readouterr()
    return types.SimpleNamespace(code=code, out=owner.out + out, err=owner.err + err,
                                 prompts=len(owner.before_prompts), before_prompt=owner.before_prompts)


class Clock:
    def __init__(self, now: int) -> None:
        self.now = now

    def __call__(self) -> int:
        return self.now


@pytest.fixture
def env(ring_env, monkeypatch):
    """Clean ring state, no reading row before or after the test, and the store's clock at NOW."""
    from conftest import _test_data_dir_in_use

    def clear():
        _test_data_dir_in_use()
        with tx() as conn:
            for table in ("heart_rate", "temperature", "ring_battery"):
                conn.execute(f"DELETE FROM {table}")

    clear()
    clock = Clock(NOW)
    monkeypatch.setattr(store, "clock_ms", clock)
    ring_env.clock = clock
    yield ring_env
    clear()


def registered(serial=SERIAL, cutover=CUTOVER, tz=NEW_YORK) -> int:
    """A ring registered at `cutover` (so that is its start), with a stored batch, failed chunks, decoded state."""
    ring_id = register(serial, tz=tz, now=cutover)
    ingest([rec(1)], serial=serial, now=cutover + HOUR)
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0, failed_chunks = ? WHERE ring_id = ?", (FAILED, ring_id))
    return ring_id


def decode_state(ring_id: int):
    return one("SELECT pending, redecode_from_ms, redecode_requests, failed_chunks FROM ring_decode_state "
               "WHERE ring_id = ?", (ring_id,))


def add_reading(table, local: datetime, ring_id=None, value=None) -> None:
    stamp = db.sql_datetime(local)
    with tx() as conn:
        if table == "heart_rate":
            conn.execute("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?, ?, 'test', ?)",
                         (stamp, 60 if value is None else value, ring_id))
        else:
            conn.execute("INSERT INTO temperature (timestamp, skin_temp, ring_id) VALUES (?, ?, ?)",
                         (stamp, 33.0 if value is None else value, ring_id))


# --- root -------------------------------------------------------------------------------------------

ROOT_REFUSED = [
    ("authorise", "RING0003"),
    ("set-cutover", SERIAL, "2027-01-04T08:30:00Z", "--force"),
    ("set-clean-before", SERIAL),
    ("set-clean-before", SERIAL, "--reset-at", "2027-01-04T08:30:00Z", "--write"),
    ("end-ownership", SERIAL, "--force"),
    ("redecode",),
    ("redecode", "--serial", SERIAL, "--from", "2027-01-07"),
    ("status",),
    ("allow-reset", SERIAL, "--device", "phone"),
    ("allow-reset", SERIAL, "--device", "phone", "--to", "other"),
    ("mark-reset", SERIAL),
    ("mark-reset", SERIAL, "--to", "phone"),
    ("mark-reset", SERIAL, "--clear"),
    ("diag",),
    ("diag", "phone", "--delete"),
]


@pytest.mark.parametrize("argv", ROOT_REFUSED)
def test_the_commands_refuse_to_run_as_root(env, capsys, monkeypatch, argv):
    registered()
    before = snapshot()
    monkeypatch.setattr(os, "geteuid", lambda: 0)
    r = run(capsys, monkeypatch, "ring", *argv, lines=[SERIAL])  # an answer that would confirm
    assert r.code == 1 and "root" in r.err
    assert r.prompts == 0
    assert snapshot() == before


# The CLI as root would run it: geteuid is 0 before any backend module is imported. Exit 99 means the database
# module was imported (it creates oura_database.db when it loads).
_AS_ROOT = r"""
import os, sys
os.geteuid = lambda: 0
from backend.src import cli
code = cli.main(sys.argv[1:])
sys.exit(99 if "backend.src.database" in sys.modules else code)
"""


def _child_env(data_dir) -> dict:
    return dict(os.environ, CRACKED_OURA_DATA_DIR=str(data_dir), PYTHONPATH=str(REPO_ROOT))


@pytest.mark.parametrize("argv", ROOT_REFUSED)
def test_a_command_refused_to_root_leaves_the_data_directory_empty(tmp_path, argv):
    data_dir = tmp_path / "data"
    data_dir.mkdir(mode=0o700)
    done = subprocess.run([sys.executable, "-c", _AS_ROOT, "ring", *argv], cwd=REPO_ROOT, env=_child_env(data_dir),
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    assert done.returncode == 1, done.stderr
    assert "root" in done.stderr
    assert list(data_dir.iterdir()) == []


# --- authorise (A4) ---------------------------------------------------------------------------------

def test_authorise_creates_the_ring_and_is_idempotent(env, capsys, monkeypatch):
    r = run(capsys, monkeypatch, "ring", "authorise", SERIAL)
    assert r.code == 0 and "authorised" in r.out
    first = rows("SELECT * FROM ring_device")
    assert len(first) == 1
    assert one("SELECT serial, created_at_ms, cutover_utc_ms FROM ring_device") == (SERIAL, NOW, None)

    env.clock.now = NOW + DAY  # a second run later changes nothing, not even the authorisation time
    again = run(capsys, monkeypatch, "ring", "authorise", SERIAL)
    assert again.code == 0 and "already authorised" in again.out
    assert rows("SELECT * FROM ring_device") == first


def test_authorise_leaves_a_registered_ring_as_it_is(env, capsys, monkeypatch):
    registered()
    before = snapshot()
    assert run(capsys, monkeypatch, "ring", "authorise", SERIAL).code == 0
    assert snapshot() == before


@pytest.mark.parametrize("serial", ["RING-1", "A" * 33, "ring 1", "RÏNG1"])
def test_authorise_refuses_a_serial_outside_the_pattern(env, capsys, monkeypatch, serial):
    r = run(capsys, monkeypatch, "ring", "authorise", serial)
    assert r.code == 1 and "1 to 32 letters and digits" in r.err
    assert rows("SELECT * FROM ring_device") == []


@pytest.mark.parametrize("role, serial, allowed", [
    ("live", "RING0001", True),
    ("live", "SYNTHETIC0001", False),
    ("scratch", "SYNTHETIC0001", True),
    ("scratch", "RING0001", False),
    (None, "RING0001", False),
])
def test_authorise_takes_only_a_serial_the_role_accepts(env, capsys, monkeypatch, role, serial, allowed):
    env.set_role(role)
    r = run(capsys, monkeypatch, "ring", "authorise", serial)
    assert (r.code == 0) == allowed, r.err
    assert rows("SELECT serial FROM ring_device") == ([(serial,)] if allowed else [])


# --- set-cutover (D2, a1 D2-3, C3-D2, a14 F-6, N16-2) -------------------------------------------------

NEW_START = "2027-01-04T09:30:00+01:00"          # 08:30 UTC, 03:30 in New York
NEW_START_MS = ms(2027, 1, 4, 8, 30)


def test_set_cutover_moves_the_start_after_showing_it_and_the_typed_serial(env, capsys, monkeypatch):
    ring_id = registered()
    with tx() as conn:
        conn.execute("UPDATE ring_device SET cutover_clamped_from_ms = 123")
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[SERIAL])
    assert r.code == 0, r.err
    # Before the confirmation: the old and the new start in the ring's zone, and what moving earlier means.
    assert r.prompts == 1
    shown = r.before_prompt[0]
    assert "2027-01-06T07:00:00" in shown and "2027-01-04T03:30:00" in shown
    assert "stay beside" in shown
    assert one("SELECT cutover_utc_ms, cutover_at, cutover_clamped_from_ms FROM ring_device") == (
        NEW_START_MS, "2027-01-04 03:30:00.000000", None)
    # One request, from the earlier of the old and the new start, and the failed chunks emptied.
    assert decode_state(ring_id) == (1, NEW_START_MS, 1, "{}")


def test_set_cutover_later_requests_from_the_old_start_and_never_raises_a_request(env, capsys, monkeypatch):
    ring_id = registered()
    later = "2027-01-07T00:00:00-05:00"
    assert run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, later, "--force", lines=[SERIAL]).code == 0
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == ms(2027, 1, 7, 5)
    assert decode_state(ring_id) == (1, CUTOVER, 1, "{}")
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET pending = 0, redecode_from_ms = 5")
    assert run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[SERIAL]).code == 0
    assert decode_state(ring_id) == (1, 5, 2, "{}")  # the standing lower request stays; the request is counted


def test_the_start_line_noted_with_its_offset_gives_the_old_start_back_after_a_restore(env, capsys, monkeypatch):
    """
    docs/setup.md step 6.9 and docs/disaster-restore.md: the owner notes the `start` line of `ring status` with the
    zone's UTC offset. After a restore from an archive taken before registration, the app registers the ring again
    and its start is that moment; `set-cutover <serial> <noted start> --force` with the typed serial puts it back.
    """
    register(SERIAL, tz=NEW_YORK, now=CUTOVER)
    (noted,) = [line.split()[1] for line in status_run(capsys, monkeypatch).splitlines()
                if line.strip().startswith("start ")]
    assert noted == "2027-01-06T07:00:00"
    with tx() as conn:  # the restored archive: authorised, never registered
        conn.execute("DELETE FROM ring_timezone")
        conn.execute("UPDATE ring_device SET cutover_utc_ms = NULL, cutover_at = NULL, registered_at_ms = NULL")
    register(SERIAL, tz=NEW_YORK, now=NOW - DAY)
    assert one("SELECT cutover_utc_ms FROM ring_device") == (NOW - DAY,)
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, noted + "-05:00", "--force", lines=[SERIAL])
    assert r.code == 0 and r.prompts == 1, r.err
    assert one("SELECT cutover_utc_ms FROM ring_device") == (CUTOVER,)


def test_set_cutover_refuses_without_force(env, capsys, monkeypatch):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, lines=[SERIAL])
    assert r.code == 1 and "--force" in r.err
    assert r.prompts == 0
    assert snapshot() == before


@pytest.mark.parametrize("text", ["2027-01-04T09:30:00", "2027-01-04", "2027-01-04 09:30", "2027-01-04T09:30:00.5"])
def test_set_cutover_refuses_a_time_without_an_offset(env, capsys, monkeypatch, text):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, text, "--force", lines=[SERIAL])
    assert r.code == 1 and "no UTC offset" in r.err
    assert r.prompts == 0
    assert snapshot() == before


@pytest.mark.parametrize("text", ["yesterday", "2027-13-01T00:00:00Z", "", "2027-01-04T25:00:00+01:00"])
def test_set_cutover_refuses_text_that_is_not_a_time(env, capsys, monkeypatch, text):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, text, "--force")
    assert r.code == 1 and "ISO 8601" in r.err
    assert snapshot() == before


def _end(serial, end_ms):
    with tx() as conn:
        store.end_ownership(conn, serial, end_ms, NOW, force=True)


@pytest.mark.parametrize("case", ["unknown_ring", "not_registered", "before_created", "in_future", "not_before_end",
                                  "overlap", "before_export_rows"])
def test_set_cutover_applies_the_validation_of_d2_and_changes_nothing(env, capsys, monkeypatch, case):
    serial, new = SERIAL, NEW_START
    if case == "unknown_ring":
        serial = "NOPE1"
    elif case == "not_registered":
        authorise(OTHER)
        serial = OTHER
    else:
        registered()
    if case == "before_created":
        new = "2026-12-31T23:59:59Z"                        # CREATED is 2027-01-01 00:00 UTC
    elif case == "in_future":
        new = "2027-01-15T12:00:01Z"                        # one second after NOW
    elif case == "not_before_end":
        _end(SERIAL, ms(2027, 1, 9))
        new = "2027-01-09T00:00:00Z"
    elif case == "overlap":
        _end(SERIAL, ms(2027, 1, 9))
        registered(OTHER, cutover=ms(2027, 1, 10))
        serial, new = OTHER, "2027-01-08T23:59:59Z"         # before the first ring's end (N16-2)
    elif case == "before_export_rows":
        add_reading("heart_rate", datetime(2027, 1, 5, 9, 0))   # an Oura reading at 09:00 New York, after 03:30
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", serial, new, "--force", lines=[serial])
    assert r.code == 1
    assert store.INTERVAL_REFUSALS[case] in r.err and "Nothing was changed" in r.err
    assert r.prompts == 0                                   # refused before the typed confirmation
    assert snapshot() == before


def test_set_cutover_with_allow_overlap_says_what_it_does_to_the_nights(env, capsys, monkeypatch):
    ring_id = registered()
    add_reading("heart_rate", datetime(2027, 1, 5, 9, 0))
    add_reading("temperature", datetime(2027, 1, 5, 10, 0))
    refused = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force")
    assert refused.code == 1 and "--allow-overlap" in refused.err
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", "--allow-overlap",
            lines=[SERIAL])
    assert r.code == 0, r.err
    assert "2 readings imported from Oura lie after the new start" in r.before_prompt[0]
    assert "statistics" in r.before_prompt[0]
    assert one("SELECT cutover_utc_ms FROM ring_device")[0] == NEW_START_MS
    assert decode_state(ring_id)[:3] == (1, NEW_START_MS, 1)


_REFUSED_BEFORE_EXPORT = (f"Error: {store.INTERVAL_REFUSALS['before_export_rows']} The newest is at {{newest}} local "
                          "time (Oura's export has no UTC offset). {after_it} Or, to move it there anyway, add "
                          "--allow-overlap. Nothing was changed.\n")


def _export_reading_and_its_neighbours(ring_id: int, newest_in: str, newest: datetime) -> None:
    other = "temperature" if newest_in == "heart_rate" else "heart_rate"
    add_reading(other, newest - timedelta(hours=1))
    add_reading(newest_in, newest)
    add_reading(other, newest + timedelta(days=1), ring_id=ring_id)    # the ring's own reading does not count


@pytest.mark.parametrize("newest_in, newest, suggested, short, berlin_from", [
    ("heart_rate", datetime(2027, 1, 5, 10, 15, 30, 500000), "2027-01-05T10:15:31-05:00", "2027-01-05T10:15:30-05:00",
     None),
    ("temperature", datetime(2027, 1, 5, 10, 15, 30, 500000), "2027-01-05T10:15:31-05:00", "2027-01-05T10:15:30-05:00",
     None),
    # New York skips from 02:00 to 03:00 that night. A second after the reading, with the offset after the change,
    # is 01:00 in New York: refused. The suggestion is the first instant after the gap.
    ("heart_rate", datetime(2027, 3, 14, 1, 59, 59, 400000), "2027-03-14T03:00:00-04:00", "2027-03-14T02:00:00-04:00",
     None),
    # 01:00 to 02:00 comes twice that night. 01:30:01 the first time (-04:00) is already after the reading by its
    # local time, so that is the suggestion, not the same time an hour later (-05:00).
    ("heart_rate", datetime(2027, 11, 7, 1, 30, 0, 500000), "2027-11-07T01:30:01-04:00", "2027-11-07T01:30:00-04:00",
     None),
    # A ring that later moved to Berlin: the reading's time read in Berlin is 09:15:31Z, which the ring's log puts
    # at 04:15:31 in New York, before the reading. Only the check drops it.
    ("heart_rate", datetime(2027, 1, 5, 10, 15, 30, 500000), "2027-01-05T10:15:31-05:00", "2027-01-05T10:15:30-05:00",
     ms(2027, 1, 12)),
], ids=["heart_rate", "temperature", "dst-gap", "dst-fold", "two-zones"])
def test_set_cutover_refusal_names_the_newest_export_reading_and_a_start_after_it(
        env, capsys, monkeypatch, newest_in, newest, suggested, short, berlin_from):
    """
    WP-O items 17, 19 and 20: disaster-restore.md says to start just after the newest Oura reading, so the refusal names
    it (the value the check compares against, the newest of both tables, to the second, local time without an offset:
    the export has none) and a start after it in the ring's zone, which the same check takes. Typed back, that start is
    accepted; the reading's own time, or a second later in a DST gap, is not.
    """
    ring_id = registered()
    if berlin_from is not None:
        with tx() as conn:
            conn.execute("INSERT INTO ring_timezone (ring_id, at_ms, tz_name, utc_offset_s, device_id, batch_pk) "
                         "VALUES (?, ?, 'Europe/Berlin', 3600, 'test-phone', NULL)", (ring_id, berlin_from))
    env.clock.now = ms(2027, 12, 1)                                       # after every suggested start
    _export_reading_and_its_neighbours(ring_id, newest_in, newest)
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[SERIAL])
    assert (r.code, r.prompts) == (1, 0)
    assert r.err == _REFUSED_BEFORE_EXPORT.format(
        newest=newest.replace(microsecond=0).isoformat(),
        after_it=f"A start after it, in the ring's time zone, is {suggested}: run the command again with that time.")
    assert run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, short, "--force", lines=[SERIAL]).code == 1
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, suggested, "--force", lines=[SERIAL])
    assert r.code == 0, r.err
    expected = int(datetime.fromisoformat(suggested).timestamp() * 1000)
    assert one("SELECT cutover_utc_ms FROM ring_device WHERE serial = ?", (SERIAL,))[0] == expected


def test_set_cutover_refusal_suggests_no_start_in_the_future(env, capsys, monkeypatch):
    # WP-O item 20: a start after a reading newer than now would be refused again (in_future), so none is suggested.
    ring_id = registered()
    env.clock.now = ms(2027, 12, 1)
    _export_reading_and_its_neighbours(ring_id, "heart_rate", datetime(2027, 12, 5, 10, 15, 30, 500000))
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[SERIAL])
    assert (r.code, r.prompts) == (1, 0)
    assert r.err == _REFUSED_BEFORE_EXPORT.format(
        newest="2027-12-05T10:15:30", after_it="No start after it can be suggested now. Choose a time after it that "
        "has passed, with the ring's UTC offset at that time.")


@pytest.mark.parametrize("answer", ["RING0002", "", None])  # a wrong serial, an empty line, end of input
def test_set_cutover_without_the_typed_serial_changes_nothing(env, capsys, monkeypatch, answer):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[answer])
    assert r.code == (130 if answer is None else 1)
    assert snapshot() == before
    assert "is requested" not in r.out + r.err                           # no re-decode is said to be requested


# The re-decode is requested by the change itself, so it is said only once the change is made.
REDECODE_RUNS = {"set-cutover": ("ring", "set-cutover", SERIAL, NEW_START, "--force"),
                 "end-ownership": ("ring", "end-ownership", SERIAL)}


@pytest.mark.parametrize("command", sorted(REDECODE_RUNS))
def test_the_re_decode_line_comes_only_after_the_confirmation(env, capsys, monkeypatch, command):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, *REDECODE_RUNS[command], lines=["no"])
    assert r.code == 1 and snapshot() == before and "is requested" not in r.out + r.err
    r = run(capsys, monkeypatch, *REDECODE_RUNS[command], lines=[SERIAL])
    assert r.code == 0, r.err
    assert "is requested" not in r.before_prompt[0]
    assert "is requested and the failed chunks are cleared" in r.out[len(r.before_prompt[0]):]


class _Pipe:
    """stdout to a pipe or a file: what is written reaches `log` only when it is flushed."""

    def __init__(self, log):
        self.log, self.held = log, []

    def write(self, text):
        self.held.append(text)
        return len(text)

    def flush(self):
        self.log.append("".join(self.held))
        self.held.clear()


@pytest.mark.parametrize("command, shown", [("set-cutover", "its start moves from"),
                                            ("end-ownership", "its ownership ends at")])
def test_what_the_owner_confirms_reaches_a_pipe_before_the_typed_serial_prompt(env, monkeypatch, command, shown):
    """a1 D2-3 with stdout and stderr to one pipe (`2>&1 | tee log`): the facts come before the prompt."""
    registered()
    log, seen = [], []
    monkeypatch.setattr(sys, "stdout", _Pipe(log))
    monkeypatch.setattr(sys, "stderr", types.SimpleNamespace(write=log.append, flush=lambda: None))
    monkeypatch.setattr(sys, "stdin", types.SimpleNamespace(
        readline=lambda *a: seen.append("".join(log)) or SERIAL + "\n"))
    assert cli.main(list(REDECODE_RUNS[command])) == 0
    assert len(seen) == 1
    assert shown in seen[0] and seen[0].index(shown) < seen[0].index("Type the serial")


def test_set_cutover_checks_everything_again_when_it_applies_the_change(env, capsys, monkeypatch):
    """An Oura reading imported while the owner types makes the start invalid: the change is refused then."""
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "set-cutover", SERIAL, NEW_START, "--force", lines=[SERIAL],
            on_prompt=lambda: add_reading("heart_rate", datetime(2027, 1, 5, 9, 0)))
    assert r.code == 1 and store.INTERVAL_REFUSALS["before_export_rows"] in r.err
    assert snapshot() == before


# --- end-ownership (D2, a1 D2-3, a14 F-6) -------------------------------------------------------------

def test_end_ownership_of_a_ring_with_no_cutover_is_an_error(env, capsys, monkeypatch):
    authorise(SERIAL)
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--force", lines=[SERIAL])
    assert r.code == 1 and store.INTERVAL_REFUSALS["not_registered"] in r.err
    assert r.prompts == 0
    assert snapshot() == before


def test_end_ownership_ends_now_by_default_after_showing_the_end(env, capsys, monkeypatch):
    ring_id = registered()
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, lines=[SERIAL])
    assert r.code == 0, r.err
    assert "2027-01-15T07:00:00" in r.before_prompt[0] and "cannot be reopened" in r.before_prompt[0]
    assert one("SELECT end_utc_ms, end_at FROM ring_device") == (NOW, "2027-01-15 07:00:00.000000")
    # The request is from the earlier of "no end" (the cutover) and the new end; failed chunks emptied.
    assert decode_state(ring_id) == (1, CUTOVER, 1, "{}")
    assert service.status(False)["rings"][0]["state"] == "ended"


@pytest.mark.parametrize("table", ["heart_rate", "temperature"])
def test_end_ownership_needs_force_when_decoded_rows_lie_after_the_end(env, capsys, monkeypatch, table):
    ring_id = registered()
    add_reading(table, datetime(2027, 1, 10, 7, 0), ring_id=ring_id)   # the ring's own row, at the end exactly
    at = "2027-01-10T12:00:00Z"                                         # 07:00 in New York
    before = snapshot()
    refused = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--at", at, lines=[SERIAL])
    assert refused.code == 1 and "--force" in refused.err
    assert refused.prompts == 0
    assert snapshot() == before

    forced = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--at", at, "--force", lines=[SERIAL])
    assert forced.code == 0, forced.err
    assert "removes them" in forced.before_prompt[0]
    assert one("SELECT end_utc_ms FROM ring_device")[0] == ms(2027, 1, 10, 12)
    assert decode_state(ring_id) == (1, CUTOVER, 1, "{}")


def test_end_ownership_without_decoded_rows_after_the_end_needs_no_force(env, capsys, monkeypatch):
    ring_id = registered()
    add_reading("heart_rate", datetime(2027, 1, 10, 6, 59), ring_id=ring_id)   # before the end
    add_reading("heart_rate", datetime(2027, 1, 12, 6, 0))                      # an Oura row after it
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--at", "2027-01-10T07:00:00-05:00",
            lines=[SERIAL])
    assert r.code == 0, r.err
    assert "removes them" not in r.out
    assert one("SELECT end_utc_ms FROM ring_device")[0] == ms(2027, 1, 10, 12)


@pytest.mark.parametrize("at, problem", [
    ("2027-01-10T07:00:00", "no UTC offset"),
    ("2027-01-10", "no UTC offset"),
    ("2027-01-06T12:00:00Z", "INTERVAL:not_after_cutover"),
    ("2027-01-15T12:00:01Z", "INTERVAL:in_future"),
])
def test_end_ownership_refuses_a_bad_end(env, capsys, monkeypatch, at, problem):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--at", at, "--force", lines=[SERIAL])
    assert r.code == 1
    expected = store.INTERVAL_REFUSALS[problem[9:]] if problem.startswith("INTERVAL:") else problem
    assert expected in r.err
    assert r.prompts == 0
    assert snapshot() == before


def test_end_ownership_cannot_end_twice(env, capsys, monkeypatch):
    registered()
    _end(SERIAL, ms(2027, 1, 9))
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--force", lines=[SERIAL])
    assert r.code == 1 and store.INTERVAL_REFUSALS["already_ended"] in r.err
    assert snapshot() == before


def test_end_ownership_without_the_typed_serial_changes_nothing(env, capsys, monkeypatch):
    registered()
    before = snapshot()
    assert run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, lines=["no"]).code == 1
    assert snapshot() == before


def test_end_ownership_checks_again_when_it_applies_the_end(env, capsys, monkeypatch):
    ring_id = registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "end-ownership", SERIAL, "--at", "2027-01-10T12:00:00Z", lines=[SERIAL],
            on_prompt=lambda: add_reading("heart_rate", datetime(2027, 1, 11, 1, 0), ring_id=ring_id))
    assert r.code == 1 and store.INTERVAL_REFUSALS["decoded_rows_after_end"] in r.err
    before["ring_device"] = rows("SELECT * FROM ring_device ORDER BY rowid")
    assert snapshot() == before
    assert one("SELECT end_utc_ms FROM ring_device")[0] is None


# --- redecode (a14 F-6: through store.request_redecode) ---------------------------------------------------

def test_redecode_sets_the_request_from_the_start_and_clears_failed_chunks(env, capsys, monkeypatch):
    ring_id = registered()
    r = run(capsys, monkeypatch, "ring", "redecode", "--serial", SERIAL)
    assert r.code == 0, r.err
    assert decode_state(ring_id) == (1, CUTOVER, 1, "{}")
    # Run again: counted again, never raised.
    assert run(capsys, monkeypatch, "ring", "redecode", "--serial", SERIAL).code == 0
    assert decode_state(ring_id) == (1, CUTOVER, 2, "{}")


def test_redecode_from_a_date_covers_that_whole_local_date_in_any_zone(env, capsys, monkeypatch):
    ring_id = registered()
    assert run(capsys, monkeypatch, "ring", "redecode", "--from", "2027-01-12").code == 0
    assert decode_state(ring_id) == (1, ms(2027, 1, 11, 10), 1, "{}")   # 2027-01-12 00:00 at UTC+14
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET redecode_from_ms = 7")
    assert run(capsys, monkeypatch, "ring", "redecode", "--from", "2027-01-08").code == 0
    assert decode_state(ring_id)[1:3] == (7, 2)                          # the MIN form: a lower request stays


@pytest.mark.parametrize("day", ["0001-01-01", "2026-12-31"])
def test_redecode_from_before_the_ring_was_authorised_asks_from_its_authorisation(env, capsys, monkeypatch, day):
    """Heavy audit server-2: 0001-01-01 was stored as is (before year 1), no decode run could then finish, and the
    CLI raised after its commit. No row of a ring is older than its authorisation, which no start precedes (D2)."""
    ring_id = registered()
    r = run(capsys, monkeypatch, "ring", "redecode", "--from", day)
    assert (r.code, r.err) == (0, "")
    assert decode_state(ring_id) == (1, CREATED, 1, "{}")
    assert "(when it was authorised: none of its readings is older)" in r.out


def test_redecode_every_ring_by_default_and_only_the_named_one_with_serial(env, capsys, monkeypatch):
    first = registered()
    _end(SERIAL, ms(2027, 1, 9))
    second = registered(OTHER, cutover=ms(2027, 1, 10))
    with tx() as conn:                                                  # forget the request the end made
        conn.execute("UPDATE ring_decode_state SET pending = 0, redecode_from_ms = NULL, redecode_requests = 0")
    authorise("RING0003")                                             # no batch stored: nothing to decode
    r = run(capsys, monkeypatch, "ring", "redecode")
    assert r.code == 0, r.err
    assert decode_state(first) == (1, CUTOVER, 1, "{}")
    assert decode_state(second) == (1, ms(2027, 1, 10), 1, "{}")
    assert "RING0003" in r.out and "nothing to decode" in r.out
    assert rows("SELECT ring_id FROM ring_decode_state ORDER BY ring_id") == [(first,), (second,)]

    assert run(capsys, monkeypatch, "ring", "redecode", "--serial", OTHER).code == 0
    assert decode_state(first)[2] == 1 and decode_state(second)[2] == 2


def test_redecode_of_a_serial_that_is_not_authorised_changes_nothing(env, capsys, monkeypatch):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "redecode", "--serial", "NOPE1")
    assert r.code == 1 and "not authorised" in r.err
    assert snapshot() == before


@pytest.mark.parametrize("text", ["2027-1-12", "2027-02-30", "20270112", "2027-01-12T00:00:00Z", "12/01/2027"])
def test_redecode_refuses_a_from_that_is_not_a_date(env, capsys, monkeypatch, text):
    registered()
    before = snapshot()
    r = run(capsys, monkeypatch, "ring", "redecode", "--from", text)
    assert r.code == 1 and "YYYY-MM-DD" in r.err
    assert snapshot() == before


# --- status (v3 B1, C; a1 A4-1, C-1; C3-A4; a10 F-4; a14 A-4, P-2; a15 A-4, D-1 point 7; a16/a17 S) ---------

def status_run(capsys, monkeypatch):
    r = run(capsys, monkeypatch, "ring", "status")
    assert r.code == 0, r.err
    return r.out


def write_backup_status(env, at_ms):
    Path(env.data_dir, "backup_status.json").write_text(json.dumps({"last_ok_at_ms": at_ms, "archive": "x"}))


@pytest.mark.parametrize("age, warned", [(47 * HOUR, False), (48 * HOUR, False), (48 * HOUR + 1000, True),
                                         (49 * HOUR, True), (None, True)])
def test_status_prints_the_backup_time_and_warns_after_48_hours(env, capsys, monkeypatch, age, warned):
    registered()
    if age is not None:
        write_backup_status(env, NOW - age)
    out = status_run(capsys, monkeypatch)
    if age is None:
        assert "no successful backup is recorded" in out
    else:
        assert f"last success {cli._when(NOW - age)}" in out
    assert ("Warning: the last successful backup is older than 48 hours" in out
            or "Warning: no successful backup" in out) == warned


def test_status_prints_the_key_warning_until_both_copies_are_confirmed(env, capsys, monkeypatch):
    registered()
    out = status_run(capsys, monkeypatch)
    assert service.KEY_WARNING in out and "key             none stored" in out
    assert "The key is not yet proven on the ring." in out
    key = bytes.fromhex("4431967d8bacc2659743142b68391d9a")              # the shared vector of design C
    keys.escrow(SERIAL, key, "0a0b0c0d")
    out = status_run(capsys, monkeypatch)
    assert service.KEY_WARNING in out and "fingerprint bdf60c75ce75c838" in out and "1 of 2" in out
    keys.mark_verified(SERIAL, keys.key_sha256(key), True)
    out = status_run(capsys, monkeypatch)
    assert service.KEY_WARNING not in out and "2 of 2" in out and "not yet proven" not in out
    assert "4431967d" not in out and "4431" not in out.replace("bdf60c75ce75c838", "")   # never the key


def test_status_with_an_unreadable_key_file_says_the_key_is_unknown(env, capsys, monkeypatch):
    """Final audit m-D6, the CLI half: the server answers UNKNOWN_KEY_BLOCK, which is not "none stored"."""
    registered()
    path = Path(env.data_dir) / keys.FILE_NAME
    path.mkdir()                                                      # a read error
    try:
        keys._reset_for_tests()
        out = status_run(capsys, monkeypatch)
    finally:
        path.rmdir()
    assert "key             unknown (key file unreadable)" in out and "none stored" not in out
    assert service.KEY_FILE_WARNING in out


def test_status_escapes_control_characters_a_device_registered(env, capsys, monkeypatch):
    """Final audit server-upload-2: registration attributes may hold ESC, BEL and C1 controls; status shows them
    escaped, so a device token cannot hide warning lines or drive the owner's terminal."""
    register(attrs={"hardware_id": "HW\x1b]0;owned\x07", "firmware": "2.0\x1b[8m\x9b2J\x7f"}, now=CUTOVER)
    ingest([rec(1)], now=CUTOVER + HOUR)
    out = status_run(capsys, monkeypatch)
    assert "hardware        HW\\x1b]0;owned\\x07, firmware 2.0\\x1b[8m\\x9b2J\\x7f" in out
    assert not any(c in out for c in "\x1b\x07\x9b\x7f")


def test_status_prints_what_get_status_returns_and_no_reading_value(env, capsys, monkeypatch):
    ring_id = registered()
    device_id, _ = devices.create_device("phone", CERT)
    ingest([rec(1000), rec(2000)], device=device_id, now=NOW - HOUR)
    write_backup_status(env, NOW - HOUR)
    # Readings with values that appear nowhere else: the ring's own and Oura's.
    add_reading("heart_rate", datetime(2027, 1, 14, 3, 0), ring_id=ring_id, value=157)
    add_reading("heart_rate", datetime(2027, 1, 5, 3, 0), value=163)
    add_reading("temperature", datetime(2027, 1, 14, 3, 5), ring_id=ring_id, value=36.789)
    add_reading("temperature", datetime(2027, 1, 5, 3, 5), value=35.4321)
    out = status_run(capsys, monkeypatch)
    ring = service.status(True)["rings"][0]
    for shown in (f"Ring {SERIAL}: registered", "start           2027-01-06T07:00:00", "3 stored",
                  "2 received in the last 24 hours", "by phone, 2 records", "newest reading  2027-01-14T03:00:00",
                  "phone: active", "Instance role:   live"):
        assert shown in out, shown
    assert ring["records_total"] == 3 and ring["last_record_local"] == "2027-01-14T03:00:00"
    for value in ("157", "163", "36.789", "35.4321", "36.79", "35.43"):
        assert value not in out, value
    assert "cor1_" not in out


def test_status_shows_the_last_upload_count_only_above_zero(env, capsys, monkeypatch):
    """WP-F review: a sync usually ends with an empty final batch, after which "0 records" would always show."""
    registered()
    device_id, _ = devices.create_device("phone", CERT)
    ingest([rec(1000), rec(2000)], device=device_id, now=NOW - HOUR)
    assert f"  last upload     {cli._when(NOW - HOUR)} by phone, 2 records\n" in status_run(capsys, monkeypatch)
    ingest([], device=device_id, now=NOW, final=True)
    out = status_run(capsys, monkeypatch)
    assert f"  last upload     {cli._when(NOW)} by phone\n" in out and "0 records" not in out


def test_status_counts_the_activity_records_without_met_values(env, capsys, monkeypatch):
    ring_id = registered()
    assert "  activity records without MET values none\n" in status_run(capsys, monkeypatch)
    ingest([rec(1000), rec(2000)])
    with tx() as conn:
        conn.execute("UPDATE ring_record SET tag = 80 WHERE ring_id = ? AND ring_ms = 2000", (ring_id,))
        conn.execute("INSERT INTO ring_decode_error (record_id, decoder_version, error) "
                     "SELECT id, 5, 'KeyError' FROM ring_record WHERE ring_id = ?", (ring_id,))
    out = status_run(capsys, monkeypatch)
    assert "failed records 3," in out                       # registered() stored one too
    assert "  activity records without MET values 1\n" in out


def test_status_with_no_role_is_an_error(env, capsys, monkeypatch):
    env.set_role(None)
    r = run(capsys, monkeypatch, "ring", "status")
    assert r.code == 1 and "role" in r.err


def test_status_with_no_ring_says_so(env, capsys, monkeypatch):
    out = status_run(capsys, monkeypatch)
    assert "none authorised" in out and "Backup:" in out


def test_status_shows_the_counters_of_a1_a4_1_only_when_non_zero(env, capsys, monkeypatch):
    ring_id = registered()
    out = status_run(capsys, monkeypatch)
    for absent in ("dated outside", "more than one clock segment", "were not written", "ten times",
                   "could not be dated", "far from the night", "lie after this ring's start", "moved later",
                   "disagree with the ring's counter"):
        assert absent not in out, absent
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET outside_interval_records = 4, ambiguous_records = 5, "
                     "collided_rows = 6, undated_windows = 7, far_windows = 8, dropped_anchors = 9 "
                     "WHERE ring_id = ?", (ring_id,))
        conn.execute("UPDATE ring_device SET cutover_clamped_from_ms = ?", (CUTOVER - HOUR,))
    add_reading("heart_rate", datetime(2027, 1, 8, 1, 0))     # an Oura reading after the start (a15 A-4)
    add_reading("temperature", datetime(2027, 1, 9, 1, 0))
    out = status_run(capsys, monkeypatch)
    assert "4 records are dated outside this ring's interval" in out
    # a1 I1-1 WP2b: the set-cutover hint appears when outside_interval_records is above zero, only for a start
    # later than the noted one: the pairing minutes' records are always counted, and are left alone.
    assert ("Records from before the ring was registered, such as those of the pairing minutes, are expected: "
            "leave them. Only if the start is later than the one you noted at set-up (as after a restore from "
            f"an older archive), move it back with `cli ring set-cutover {SERIAL} <time> --force` "
            "(docs/disaster-restore.md).") in out
    assert "If these are from after the key was installed" not in out
    assert "5 records could be dated by more than one clock segment" in out
    assert "6 decoded rows were not written" in out
    assert "9 phone clock readings disagree with the ring's counter and are not used for dating." in out
    assert "dropped anchors 9" in out
    assert "7 bedtime records could not be dated, so their sleep sessions are missing." in out
    assert ("8 bedtime records arrived far from the night they describe. Rest and awake labels near a week "
            "boundary may be wrong.") in out
    assert ("2 readings imported from Oura lie after this ring's start. Run `cli ring set-cutover` to move the "
            "start if they should stay Oura's.") in out
    assert ("The ring's start was moved later so that it does not overlap readings imported from Oura. To move it "
            f"earlier, run `cli ring set-cutover {SERIAL} <time> --force --allow-overlap`.") in out


def test_status_gives_the_set_cutover_hint_for_one_record_outside_the_interval(env, capsys, monkeypatch):
    ring_id = registered()
    with tx() as conn:
        conn.execute("UPDATE ring_decode_state SET outside_interval_records = 1 WHERE ring_id = ?", (ring_id,))
    out = status_run(capsys, monkeypatch)
    assert f"move it back with `cli ring set-cutover {SERIAL} <time> --force` (docs/disaster-restore.md)." in out


def test_status_shows_the_volume_warning(env, capsys, monkeypatch):
    registered()
    monkeypatch.setattr(store, "VOLUME_WARNING_RECORDS", 1)
    ingest([rec(10), rec(20)], now=NOW - HOUR)
    out = status_run(capsys, monkeypatch)
    assert "records arrived in the last 24 hours, more than ten times a normal day" in out


def test_status_shows_an_ended_ring_and_its_end(env, capsys, monkeypatch):
    registered()
    _end(SERIAL, ms(2027, 1, 9, 12))
    out = status_run(capsys, monkeypatch)
    assert f"Ring {SERIAL}: ended" in out and "end             2027-01-09T07:00:00" in out
    assert "not yet proven on the ring." not in out.split("Warning: ")[-1]  # the proof line is for a registered ring


# The import_retry object: WP4's helpers through ring.service, and the line of a15 D-1 point 7 with a16 S.

def _status_with_retry(monkeypatch, retry):
    real = service.status

    def patched(include_devices):
        out = real(include_devices)
        out["import_retry"] = retry
        return out

    monkeypatch.setattr(service, "status", patched)


@pytest.mark.parametrize("retry, line", [
    (None, None),                                                        # a16 Z D-1: null shows no retry line
    ({"count": 0, "oldest_age_s": None, "retryable_sha256": None, "retryable_age_s": None}, None),
    ({"count": 2, "oldest_age_s": 9 * 86_400, "retryable_sha256": "ab" * 32, "retryable_age_s": 2 * 86_400 + 5},
     "A failed import is kept for retry (made 2 days ago). Run `cli import-retry --newest`."),
    ({"count": 1, "oldest_age_s": 100, "retryable_sha256": "ab" * 32, "retryable_age_s": 86_399},
     "A failed import is kept for retry (made 0 days ago)."),
    ({"count": 1, "oldest_age_s": 100, "retryable_sha256": "ab" * 32, "retryable_age_s": 86_400},
     "A failed import is kept for retry (made 1 day ago)."),
    ({"count": 3, "oldest_age_s": 40 * 86_400, "retryable_sha256": None, "retryable_age_s": 31 * 86_400},
     "3 failed imports are kept but will not be retried (expired, or older than the last completed import). "
     "They are removed after 30 days."),
    ({"count": 1, "oldest_age_s": 40 * 86_400, "retryable_sha256": None, "retryable_age_s": 40 * 86_400},
     "1 failed import is kept but will not be retried"),
])
def test_status_retry_line(env, capsys, monkeypatch, retry, line):
    _status_with_retry(monkeypatch, retry)
    out = status_run(capsys, monkeypatch)
    if line is None:
        assert "failed import" not in out and "import-retry" not in out
    else:
        assert line in out
        if retry["retryable_sha256"] is None:
            assert "import-retry" not in out                              # no line advises a copy it refuses


def test_status_retry_line_reads_retryable_age_s_not_the_oldest_age(env, capsys, monkeypatch):
    _status_with_retry(monkeypatch, {"count": 2, "oldest_age_s": 20 * 86_400, "retryable_sha256": "ab" * 32,
                                     "retryable_age_s": 3 * 86_400})
    assert "(made 3 days ago)" in status_run(capsys, monkeypatch)


def test_status_retry_line_from_the_kept_copies_themselves(env, kept, capsys, monkeypatch):
    """Through ring.service and WP4's files: the newest copy's age, and the age computed when the field is absent."""
    kept.clock.now = NOW - 9 * DAY
    kept.keep(EXPORT_A)
    kept.clock.now = NOW - 2 * DAY - HOUR
    kept.keep(EXPORT_B)
    out = status_run(capsys, monkeypatch)
    assert "A failed import is kept for retry (made 2 days ago). Run `cli import-retry --newest`." in out
    real = service.status

    def without_the_age(include_devices):
        out = real(include_devices)
        del out["import_retry"]["retryable_age_s"]          # a server from before the WP4 follow-up
        return out

    monkeypatch.setattr(service, "status", without_the_age)
    assert "(made 2 days ago)" in status_run(capsys, monkeypatch)
    kept.clock.now = NOW + 31 * DAY                         # 31 days on, both copies have expired
    monkeypatch.setattr(store, "clock_ms", Clock(NOW + 31 * DAY))
    monkeypatch.setattr(service, "status", real)
    out = status_run(capsys, monkeypatch)
    assert "2 failed imports are kept but will not be retried" in out and "import-retry" not in out


# --- retry copies: a scratch data directory, a clock and a stub import ---------------------------------

EXPORT_A, EXPORT_B, EXPORT_C = b"export A" * 700, b"export B" * 700, b"export C" * 700
SHA_A, SHA_B, SHA_C = (hashlib.sha256(x).hexdigest() for x in (EXPORT_A, EXPORT_B, EXPORT_C))


@pytest.fixture
def kept(app, tmp_path, monkeypatch):
    """
    WP4's retry files in a scratch directory, on a settable clock, with a stub import (`fail` makes the next
    import raise). The auth state follows the data directory too, so it is reset before and after.
    """
    from backend.src import sync
    from backend.src.ingestion import OuraParser

    data = tmp_path / "retry-data"
    data.mkdir(mode=0o700)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(data))
    clock = Clock(1_800_000_000_000)
    monkeypatch.setattr(sync, "_now_ms", clock)
    state = types.SimpleNamespace(error=None, imported=[])

    def parse_zip(parser, zip_path, work_dir=None):
        state.imported.append(zip_path)
        if state.error is not None:
            raise state.error

    monkeypatch.setattr(OuraParser, "parse_zip", parse_zip)

    def keep(content: bytes) -> str:
        """An import of `content` that fails, so its copy is kept; returns its hash."""
        sha = hashlib.sha256(content).hexdigest()
        path = tmp_path / f"{sha[:12]}.zip"
        path.write_bytes(content)
        state.error = RuntimeError("the import failed")
        with pytest.raises(RuntimeError):
            sync.ingest_export(str(path))
        state.error, state.imported[:] = None, []
        return sha

    def files() -> dict:
        """name -> (bytes, mtime_ns) of every file in import_retry/."""
        directory = data / "import_retry"
        if not directory.exists():
            return {}
        return {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in sorted(directory.iterdir())}

    auth._reset_state_for_tests()
    yield types.SimpleNamespace(data=data, dir=data / "import_retry", clock=clock, state=state, keep=keep,
                                files=files, sync=sync)
    auth._reset_state_for_tests()
    sync.sync_service._release()


def owner_session(app) -> TestClient:
    auth.set_password(PASSWORD)
    c = TestClient(app)
    assert c.post("/api/auth/login", json={"password": PASSWORD}).status_code == 200
    return c


def device_client(app, ring_env) -> TestClient:
    _, token = devices.create_device("phone", CERT)
    return TestClient(app, headers={"Authorization": f"Bearer {token}", "X-Client-Fingerprint": CERT})


# --- GET and POST /api/ingest/retry (a15 D-1 point 6) ----------------------------------------------------

def test_get_lists_the_kept_copies_with_their_verdicts(app, client, kept):
    assert client.get(RETRY).json() == {"copies": [], "last_completed_ms": None}
    t = kept.clock.now
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    body = client.get(RETRY).json()
    assert body == {"copies": [
        {"sha256": SHA_A, "size": len(EXPORT_A), "made_at_ms": t, "verdict": "superseded"},
        {"sha256": SHA_B, "size": len(EXPORT_B), "made_at_ms": t + HOUR, "verdict": None},
    ], "last_completed_ms": None}
    assert body == {"copies": kept.sync.import_retry_copies(kept.clock()),
                    "last_completed_ms": kept.sync.import_retry_last_completed_ms()}
    # The owner's session gets the same answer.
    assert owner_session(app).get(RETRY).json() == body


def test_get_shows_when_the_last_import_completed(app, client, kept):
    kept.keep(EXPORT_A)
    assert client.post(RETRY, json={"sha256": SHA_A}).status_code == 200
    completed = kept.clock.now
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    assert client.get(RETRY).json() == {
        "copies": [{"sha256": SHA_B, "size": len(EXPORT_B), "made_at_ms": completed + HOUR, "verdict": None}],
        "last_completed_ms": completed}


def test_post_imports_the_copy_and_a_completed_import_empties_the_directory(app, client, kept):
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 200 and res.json() == {"sha256": SHA_A, "result": "imported"}
    assert kept.state.imported == [str(kept.dir / f"{SHA_A}.zip")]        # the kept copy itself, by the service
    assert kept.files() == {}
    assert kept.sync.import_retry_last_completed_ms() == kept.clock.now


def test_post_with_the_owners_session_and_the_origin_check(app, kept):
    kept.keep(EXPORT_A)
    session = owner_session(app)
    res = session.post(RETRY, json={"sha256": SHA_A}, headers={"Origin": EVIL_ORIGIN})
    assert res.status_code == 403 and res.json() == {"detail": "Cross-origin request rejected"}
    assert kept.state.imported == [] and f"{SHA_A}.zip" in kept.files()
    res = session.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 200 and res.json()["result"] == "imported"


def test_a_device_token_gets_scope_on_both_routes(app, ring_env, kept):
    kept.keep(EXPORT_A)
    before = kept.files()
    phone = device_client(app, ring_env)
    for res in (phone.get(RETRY), phone.post(RETRY, json={"sha256": SHA_A})):
        assert res.status_code == 403 and res.json()["code"] == "scope"
    assert kept.state.imported == [] and kept.files() == before


def test_no_credentials_get_401(app, anon_client, kept):
    kept.keep(EXPORT_A)
    assert anon_client.get(RETRY).status_code == 401
    assert anon_client.post(RETRY, json={"sha256": SHA_A}).status_code == 401
    assert kept.state.imported == []


def _refused(client, kept, sha, status, reason):
    before = kept.files()
    res = client.post(RETRY, json={"sha256": sha})
    assert res.status_code == status
    assert res.json() == {"detail": kept.sync.import_retry_message(reason), "reason": reason}
    assert kept.state.imported == [] and kept.files() == before                # a refusal changes no file


def test_post_refuses_each_verdict_and_changes_no_file(app, client, kept):
    _refused(client, kept, SHA_C, 404, "unknown")
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    _refused(client, kept, SHA_A, 409, "superseded")
    (kept.data / "import_state.json").write_text(json.dumps({"last_completed_ms": kept.clock.now + 1}))
    kept.clock.now += 2
    _refused(client, kept, SHA_B, 409, "older_than_last_import")
    (kept.data / "import_state.json").unlink()
    kept.clock.now += 31 * DAY
    _refused(client, kept, SHA_B, 409, "expired")


def test_post_answers_409_while_a_sync_runs(app, client, kept):
    from backend.src.sync import BUSY_DETAIL, sync_service

    kept.keep(EXPORT_A)
    before = kept.files()
    sync_service._acquire()
    try:
        res = client.post(RETRY, json={"sha256": SHA_A})
    finally:
        sync_service._release()
    assert res.status_code == 409 and res.json() == {"detail": BUSY_DETAIL}
    assert kept.state.imported == [] and kept.files() == before


def test_a_failed_retry_keeps_the_copy(app, client, kept):
    kept.keep(EXPORT_A)
    before = kept.files()
    kept.state.error = RuntimeError("database is locked")
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 500 and res.json() == {"detail": "Ingestion failed: database is locked"}
    assert kept.state.imported == [str(kept.dir / f"{SHA_A}.zip")]
    assert kept.files() == before                                       # unchanged: not deleted, not refreshed
    assert kept.sync.import_retry_verdict(SHA_A, kept.clock()) is None   # and it may be retried again
    kept.state.error = None
    assert client.post(RETRY, json={"sha256": SHA_A}).status_code == 200
    assert kept.files() == {}


def test_a_copy_that_is_not_an_export_answers_400(app, client, kept):
    from backend.src.ingestion.manager import InvalidExportError

    kept.keep(EXPORT_A)
    kept.state.error = InvalidExportError("This ZIP does not look like an Oura export.")
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 400 and res.json() == {"detail": "This ZIP does not look like an Oura export."}
    # Whether the copy then stays is WP4's rule (amendment 17 D-1 rule 1), not this route's.


def test_the_verdict_is_taken_again_inside_the_busy_lock(app, client, kept, monkeypatch):
    """An import that completes between the first check and the retry makes the copy older than it: refused."""
    kept.keep(EXPORT_A)
    before = kept.files()
    answers = iter([None, "older_than_last_import"])
    monkeypatch.setattr(kept.sync, "import_retry_verdict", lambda sha, now: next(answers))
    res = client.post(RETRY, json={"sha256": SHA_A})
    assert res.status_code == 409 and res.json()["reason"] == "older_than_last_import"
    assert kept.state.imported == [] and kept.files() == before


@pytest.mark.parametrize("body", [
    b"", b"not json", b"[]", b'"%s"' % SHA_A.encode(), json.dumps({"sha": SHA_A}).encode(),
    json.dumps({"sha256": SHA_A, "extra": 1}).encode(), json.dumps({"sha256": SHA_A.upper()}).encode(),
    json.dumps({"sha256": SHA_A[:63]}).encode(), json.dumps({"sha256": 5}).encode(),
    json.dumps({"sha256": None}).encode(), b"[" * 3000 + b"]" * 3000, b"\xff\xfe\x00",
])
def test_post_refuses_a_malformed_body_without_echoing_it(app, client, kept, body):
    kept.keep(EXPORT_A)
    res = client.post(RETRY, content=body, headers={"Content-Type": "application/json"})
    assert res.status_code in (400, 413)
    assert res.status_code == 400 or len(body) > 4096
    assert "extra" not in res.text and SHA_A.upper() not in res.text and "not json" not in res.text
    assert kept.state.imported == []


def test_post_refuses_a_large_body(app, client, kept):
    res = client.post(RETRY, content=json.dumps({"sha256": "a" * 5000}).encode(),
                      headers={"Content-Type": "application/json"})
    assert res.status_code == 413
    assert kept.state.imported == []


def test_post_refuses_a_large_body_sent_without_its_length(app, client, kept):
    """A chunked body has no Content-Length: the cap applies while it is read."""
    kept.keep(EXPORT_A)
    before = kept.files()

    def chunks():
        yield b'{"sha256": "'
        for _ in range(5):
            yield b"a" * 1000
        yield b'"}'

    res = client.post(RETRY, content=chunks(), headers={"Content-Type": "application/json"})
    assert "content-length" not in res.request.headers and res.request.headers["transfer-encoding"] == "chunked"
    assert res.status_code == 413 and res.json() == {"detail": "The request body is too large."}
    assert kept.state.imported == [] and kept.files() == before


def test_the_retry_routes_declare_no_body_model():
    """No body model, so FastAPI cannot answer 422 with the request in it."""
    found = {(m, r.path): r for r in api_routes.router.routes if getattr(r, "path", None) == RETRY for m in r.methods}
    assert set(found) == {("GET", RETRY), ("POST", RETRY)}
    for route in found.values():
        assert route.body_field is None


# --- cli import-retry, through the service -------------------------------------------------------------

@pytest.fixture
def served(app, kept):
    """The real app on 127.0.0.1 at a port the system picks, served by uvicorn in a thread; stopped afterwards."""
    import uvicorn

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    server = uvicorn.Server(uvicorn.Config(app, lifespan="off", log_level="warning", access_log=False))
    thread = threading.Thread(target=server.run, kwargs={"sockets": [sock]}, daemon=True)
    thread.start()
    deadline = time.monotonic() + 15
    while not server.started:
        assert time.monotonic() < deadline and thread.is_alive(), "the test server did not start"
        time.sleep(0.02)
    try:
        yield types.SimpleNamespace(url=f"http://127.0.0.1:{port}", kept=kept)
    finally:
        server.should_exit = True
        thread.join(15)
        sock.close()
        assert not thread.is_alive()


@pytest.fixture
def closed_port():
    """
    A port on 127.0.0.1 where nothing listens: bound for the whole test and never listened on, so a connection
    is refused and no other process (another xdist worker, another run) can take the port meanwhile.
    """
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        yield sock.getsockname()[1]


def retry_cli(capsys, monkeypatch, *argv, stdin=""):
    monkeypatch.setattr(sys, "stdin", io.StringIO(stdin))
    code = cli.main(["import-retry", *argv])
    out, err = capsys.readouterr()
    return code, out, err


def test_import_retry_lists_the_kept_copies(served, capsys, monkeypatch):
    kept = served.kept
    code, out, _ = retry_cli(capsys, monkeypatch, "--url", served.url)
    assert code == 0 and "No failed import is kept." in out
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    monkeypatch.setattr(cli, "_now_ms", lambda: kept.clock.now + HOUR)
    code, out, err = retry_cli(capsys, monkeypatch, "--url", served.url)
    assert code == 0, err
    assert SHA_A in out and SHA_B in out
    assert "superseded" in out and "may be retried" in out and "--newest" in out
    # X D-1: each copy's age, not only the time it was made.
    lines = {line.split()[0]: line for line in out.splitlines() if line.startswith("  ")}
    assert "(2 hours ago)" in lines[SHA_A] and "(1 hour ago)" in lines[SHA_B]
    assert kept.state.imported == []


def test_import_retry_newest_imports_the_kept_copy_through_the_service(served, capsys, monkeypatch):
    kept = served.kept
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    code, out, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    assert code == 0, err
    assert "was imported" in out
    assert kept.state.imported == [str(kept.dir / f"{SHA_B}.zip")]        # imported by the service, not here
    assert kept.files() == {}


def test_import_retry_by_hash_and_the_refusals(served, capsys, monkeypatch):
    kept = served.kept
    kept.keep(EXPORT_A)
    kept.clock.now += HOUR
    kept.keep(EXPORT_B)
    before = kept.files()
    code, _, err = retry_cli(capsys, monkeypatch, SHA_A.upper(), "--url", served.url)
    assert code == 1 and "A newer failed import is kept" in err and "Nothing was imported" in err
    code, _, err = retry_cli(capsys, monkeypatch, SHA_C, "--url", served.url)
    assert code == 1 and "No kept import has this hash." in err
    code, _, err = retry_cli(capsys, monkeypatch, "abc", "--url", served.url)
    assert code == 1 and "64 hex characters" in err
    assert kept.state.imported == [] and kept.files() == before
    code, out, err = retry_cli(capsys, monkeypatch, SHA_B, "--url", served.url)
    assert code == 0 and kept.files() == {}


def test_import_retry_newest_with_nothing_retryable_imports_nothing(served, capsys, monkeypatch):
    kept = served.kept
    code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    assert code == 1 and "No failed import is kept" in err
    kept.keep(EXPORT_A)
    kept.clock.now += 31 * DAY
    before = kept.files()
    code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    assert code == 1 and "expired" in err and "Nothing was imported" in err
    assert kept.state.imported == [] and kept.files() == before


def test_import_retry_reports_a_busy_service_and_a_failed_import(served, capsys, monkeypatch):
    from backend.src.sync import sync_service

    kept = served.kept
    kept.keep(EXPORT_A)
    before = kept.files()
    sync_service._acquire()
    try:
        code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    finally:
        sync_service._release()
    assert code == 1 and "busy" in err and "Nothing was imported" in err
    assert kept.state.imported == []
    kept.state.error = RuntimeError("disk I/O error")
    code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    assert code == 1 and "disk I/O error" in err and "The kept copy stays" in err
    assert kept.files() == before


def test_import_retry_with_the_service_stopped_imports_nothing(kept, closed_port, capsys, monkeypatch):
    kept.keep(EXPORT_A)
    before = kept.files()
    url = f"http://127.0.0.1:{closed_port}"
    code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", url)
    assert code == 1 and "does not answer" in err and "Nothing was imported" in err
    assert kept.state.imported == [] and kept.files() == before


def test_import_retry_signs_in_with_the_password_and_signs_out(served, capsys, monkeypatch):
    kept = served.kept
    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    kept.keep(EXPORT_A)
    code, out, err = retry_cli(capsys, monkeypatch, "--newest", "--password-stdin", "--url", served.url,
                               stdin=PASSWORD + "\n")
    assert code == 0, err
    assert kept.files() == {}
    assert auth.auth_summary()["active_sessions"] == 0                   # signed out again
    assert PASSWORD not in out + err


def test_import_retry_asks_for_the_password_at_a_no_echo_prompt(served, capsys, monkeypatch):
    import getpass

    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    asked = []
    monkeypatch.setattr(getpass, "getpass", lambda prompt="": asked.append(prompt) or PASSWORD)
    code, out, err = retry_cli(capsys, monkeypatch, "--url", served.url)
    assert code == 0, err
    assert len(asked) == 1 and "password" in asked[0].lower()
    assert auth.auth_summary()["active_sessions"] == 0


def test_import_retry_with_a_wrong_password_imports_nothing(served, capsys, monkeypatch):
    kept = served.kept
    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    kept.keep(EXPORT_A)
    before = kept.files()
    code, out, err = retry_cli(capsys, monkeypatch, "--newest", "--password-stdin", "--url", served.url,
                               stdin="not the password\n")
    assert code == 1 and "not accepted" in err and "Nothing was imported" in err
    assert "not the password" not in out + err
    assert kept.state.imported == [] and kept.files() == before


def test_import_retry_with_a_wrong_token_imports_nothing(served, capsys, monkeypatch):
    kept = served.kept
    kept.keep(EXPORT_A)
    before = kept.files()
    monkeypatch.setenv(auth.TOKEN_ENV, "another-token")
    # The service in this process reads the same variable, so it is made to refuse every launch token.
    monkeypatch.setattr(auth, "_bearer_matches", lambda headers: False)
    code, out, err = retry_cli(capsys, monkeypatch, "--newest", "--url", served.url)
    assert code == 1 and "did not accept the token in CRACKED_OURA_API_TOKEN" in err
    assert kept.state.imported == [] and kept.files() == before
    assert "another-token" not in out + err


@pytest.mark.parametrize("url, problem", [
    ("http://192.0.2.10:27419", "unencrypted"),
    ("http://example.com", "unencrypted"),
    ("ftp://127.0.0.1:27419", "--url"),
    ("http://127.0.0.1:27419/api", "--url"),
    ("http://user@127.0.0.1:27419", "--url"),
    ("http://127.0.0.1:99999", "--url"),
    ("127.0.0.1:27419", "--url"),
])
def test_import_retry_refuses_an_address_it_would_leak_credentials_to(kept, capsys, monkeypatch, url, problem):
    kept.keep(EXPORT_A)
    code, _, err = retry_cli(capsys, monkeypatch, "--newest", "--url", url)
    assert code == 1 and problem in err
    assert kept.state.imported == []


def _install_unit(home: Path, port: int) -> Path:
    """The repository's unit template, installed as the README installs it, listening on `port`."""
    unit = home / ".config" / "systemd" / "user" / "cracked-oura.service"
    unit.parent.mkdir(parents=True)
    template = (REPO_ROOT / "deploy" / "systemd" / "cracked-oura.service").read_text()
    assert template.count("\nEnvironment=CRACKED_OURA_PORT=27419\n") == 1
    unit.write_text(template.replace("@REPO@", str(REPO_ROOT)).replace("_PORT=27419", f"_PORT={port}"))
    return unit


@pytest.fixture
def no_address_settings(tmp_path, monkeypatch):
    """A home with no unit file, no system unit and no CRACKED_OURA_HOST or CRACKED_OURA_PORT in the environment."""
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setattr(cli, "SYSTEM_UNIT_FILE", tmp_path / "etc" / "cracked-oura.service")  # never the host's
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.delenv("CRACKED_OURA_HOST", raising=False)
    monkeypatch.delenv("CRACKED_OURA_PORT", raising=False)
    return home


def test_import_retry_default_address_follows_the_services_settings(no_address_settings, monkeypatch):
    assert cli._default_service_url() == ("http://127.0.0.1:8000", "the built-in default")   # api/main.py's
    unit = _install_unit(no_address_settings, 27419)
    assert cli._default_service_url() == ("http://127.0.0.1:27419", str(unit))   # the deployed service's own
    monkeypatch.setenv("CRACKED_OURA_PORT", "27420")
    assert cli._default_service_url() == ("http://127.0.0.1:27420",
                                          f"the host from {unit}, the port from the environment")
    monkeypatch.setenv("CRACKED_OURA_HOST", "0.0.0.0")
    assert cli._default_service_url() == ("http://127.0.0.1:27420", "the environment")
    monkeypatch.setenv("CRACKED_OURA_HOST", "::1")
    assert cli._default_service_url() == ("http://[::1]:27420", "the environment")
    assert cli._service_url("https://oura.example:8443/") == "https://oura.example:8443"


def test_import_retry_default_address_takes_the_last_port_line_as_systemd_does(no_address_settings):
    """Audit gap-g5-2: with two `Environment=CRACKED_OURA_PORT=` lines systemd applies the last, and so must we."""
    unit = _install_unit(no_address_settings, 27419)
    two = "\nEnvironment=CRACKED_OURA_PORT=27419\nEnvironment=CRACKED_OURA_PORT=27420\n"
    unit.write_text(unit.read_text().replace("\nEnvironment=CRACKED_OURA_PORT=27419\n", two))
    assert cli._default_service_url() == ("http://127.0.0.1:27420", str(unit))


def test_the_default_address_comes_from_the_system_unit_when_it_is_installed(no_address_settings, tmp_path):
    """Q5: once deploy/systemd/system-unit.sh installed the system unit, its Environment= lines are the ones read."""
    _install_unit(no_address_settings, 27420)  # the user unit, left behind disabled
    system = tmp_path / "etc" / "cracked-oura.service"
    system.parent.mkdir()
    template = (REPO_ROOT / "deploy" / "systemd" / "cracked-oura.system.service").read_text()
    assert template.count("\nEnvironment=CRACKED_OURA_PORT=27419\n") == 1
    system.write_text(template)
    assert cli._default_service_url() == ("http://127.0.0.1:27419", str(system))


def test_import_retry_without_url_reaches_the_service_its_unit_names(served, no_address_settings, capsys,
                                                                     monkeypatch):
    """Y D-1 point 6: with no --url the owner's shell (no CRACKED_OURA_PORT) still reaches the deployed service."""
    unit = _install_unit(no_address_settings, int(served.url.rsplit(":", 1)[1]))
    served.kept.keep(EXPORT_A)
    code, out, err = retry_cli(capsys, monkeypatch)
    assert code == 0, err
    assert SHA_A in out
    assert f"The service at {served.url} (the address from {unit}; --url names another)." in err


class _NotCrackedOura(http.server.BaseHTTPRequestHandler):
    """Answers every request with `answer` (status, body) and records the requests it gets."""

    answer = (200, b"{}")
    seen: list = []

    def do_GET(self):
        self.seen.append((self.command, self.path, dict(self.headers)))
        status, body = self.answer
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_POST = do_GET

    def log_message(self, *args):
        pass


@pytest.mark.parametrize("answer", [(200, b'{"status": "ok"}'), (200, b'{"ok": false}'), (200, b"ok"),
                                    (404, b'{"ok": true}')])
def test_import_retry_gives_no_password_to_a_listener_that_is_not_cracked_oura(capsys, monkeypatch, answer):
    import getpass

    monkeypatch.delenv(auth.TOKEN_ENV)
    asked = []
    monkeypatch.setattr(getpass, "getpass", lambda prompt="": asked.append(prompt) or PASSWORD)
    handler = type("H", (_NotCrackedOura,), {"answer": answer, "seen": []})
    server = http.server.HTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        url = f"http://127.0.0.1:{server.server_address[1]}"
        code, out, err = retry_cli(capsys, monkeypatch, "--newest", "--url", url)
    finally:
        server.shutdown()
        server.server_close()
    assert code == 1 and "not as Cracked Oura does" in err and "Nothing was imported" in err
    assert asked == []                                                # the password was never asked for
    assert [(m, p) for m, p, _ in handler.seen] == [("GET", "/api/health")]
    assert PASSWORD not in repr(handler.seen)


class _Redirecting(http.server.BaseHTTPRequestHandler):
    """Answers every request with a redirect to `target`, and records the requests it gets."""

    target = ""
    seen: list = []

    def do_GET(self):
        self.seen.append((self.path, dict(self.headers)))
        self.send_response(302)
        self.send_header("Location", self.target + self.path)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_POST = do_GET

    def log_message(self, *args):
        pass


def test_import_retry_never_follows_a_redirect(monkeypatch):
    """A redirect could carry the token to another address: it is not followed."""
    servers = []
    try:
        for _ in range(2):
            server = http.server.HTTPServer(("127.0.0.1", 0), type("H", (_Redirecting,), {"seen": []}))
            threading.Thread(target=server.serve_forever, daemon=True).start()
            servers.append(server)
        first, second = servers
        first.RequestHandlerClass.target = f"http://127.0.0.1:{second.server_address[1]}"
        client = cli._Service(f"http://127.0.0.1:{first.server_address[1]}")
        client._credential = {"Authorization": "Bearer secret-for-the-test"}
        status, _, _ = client.call("GET", "/api/health")
        assert status == 302
        assert len(first.RequestHandlerClass.seen) == 1 and second.RequestHandlerClass.seen == []
    finally:
        for server in servers:
            server.shutdown()
            server.server_close()


_NO_DATABASE = r"""
import sys
from backend.src import cli
code = cli.main(sys.argv[1:])
sys.exit(99 if "backend.src.database" in sys.modules or "backend.src.sync" in sys.modules else code)
"""


def test_import_retry_in_its_own_process_opens_no_database_and_imports_through_the_service(served, tmp_path):
    """The command never imports in its own process: no database module, no data directory, and still imported."""
    kept = served.kept
    kept.keep(EXPORT_A)
    own = tmp_path / "cli-data"                                        # the child's data directory: never created
    child = dict(_child_env(own), CRACKED_OURA_API_TOKEN=TEST_TOKEN)
    listed = subprocess.run([sys.executable, "-c", _NO_DATABASE, "import-retry", "--url", served.url], cwd=REPO_ROOT,
                            env=child, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    assert listed.returncode == 0, listed.stderr
    assert SHA_A in listed.stdout
    done = subprocess.run([sys.executable, "-c", _NO_DATABASE, "import-retry", "--newest", "--url", served.url],
                          cwd=REPO_ROOT, env=child, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          timeout=120)
    assert done.returncode == 0, done.stderr
    assert kept.state.imported == [str(kept.dir / f"{SHA_A}.zip")] and kept.files() == {}
    assert not own.exists()


# --- cli import <zip>, through the service -------------------------------------------------------------

def import_cli(capsys, monkeypatch, *argv, stdin=""):
    monkeypatch.setattr(sys, "stdin", io.StringIO(stdin))
    code = cli.main(["import", *argv])
    out, err = capsys.readouterr()
    return code, out, err


@pytest.fixture
def received(served, monkeypatch):
    """The bytes of each upload the service's importer was given (in place of the stub's path list)."""
    from backend.src.ingestion import OuraParser

    seen = []

    def parse_zip(parser, zip_path, work_dir=None):
        seen.append((Path(zip_path).read_bytes(), Path(zip_path).parent.name))
        if served.kept.state.error is not None:
            raise served.kept.state.error

    monkeypatch.setattr(OuraParser, "parse_zip", parse_zip)
    return seen


class _WatchedExport:
    """The export file cli import opens, recording each read's size; it can fail the reads after the first few."""

    def __init__(self, path, mode, fail_after=None):
        self._file, self.sizes, self._fail_after = builtins.open(path, mode), [], fail_after

    def read(self, size=-1):
        self.sizes.append(size)
        if self._fail_after is not None and len(self.sizes) > self._fail_after:
            raise OSError(errno.EIO, "Input/output error")
        return self._file.read(size)

    def __getattr__(self, name):
        return getattr(self._file, name)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self._file.close()


def watch_export(monkeypatch, fail_after=None):
    opened = []

    def watched_open(path, mode="r", *args, **kwargs):
        opened.append(_WatchedExport(path, mode, fail_after))
        return opened[-1]

    monkeypatch.setattr(cli, "open", watched_open, raising=False)  # shadows the builtin in cli only
    return opened


def test_import_uploads_the_export_and_the_service_imports_it(served, received, tmp_path, capsys, monkeypatch):
    served.kept.keep(EXPORT_A)                                          # a kept copy, removed by a completed import
    received.clear()
    export = tmp_path / "my export.zip"
    export.write_bytes(os.urandom(3 * 1024 * 1024 + 7))                # several upload chunks
    opened = watch_export(monkeypatch)
    code, out, err = import_cli(capsys, monkeypatch, str(export), "--url", served.url)
    assert code == 0, err
    sizes = opened[0].sizes                                             # streamed: read in bounded chunks
    assert len(sizes) == 5 and all(0 < size <= cli._UPLOAD_CHUNK_BYTES for size in sizes)
    assert f"{export} was imported." in out
    assert received == [(export.read_bytes(), "uploads")]               # by the service, from its upload folder
    assert served.kept.files() == {}
    assert list((served.kept.data / "uploads").iterdir()) == []         # the upload is removed after the import


def test_import_signs_in_with_the_password_and_signs_out(served, received, tmp_path, capsys, monkeypatch):
    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_B)
    code, out, err = import_cli(capsys, monkeypatch, str(export), "--password-stdin", "--url", served.url,
                                stdin=PASSWORD + "\n")
    assert code == 0, err
    assert received == [(EXPORT_B, "uploads")]
    assert auth.auth_summary()["active_sessions"] == 0                   # signed out again
    assert PASSWORD not in out + err


def test_import_with_a_wrong_password_uploads_nothing(served, received, tmp_path, capsys, monkeypatch):
    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_B)
    code, out, err = import_cli(capsys, monkeypatch, str(export), "--password-stdin", "--url", served.url,
                                stdin="not the password\n")
    assert code == 1 and "not accepted" in err and "Nothing was imported" in err
    assert "not the password" not in out + err
    assert received == []


def test_import_reports_what_the_service_refused(served, received, tmp_path, capsys, monkeypatch):
    from backend.src.ingestion.manager import InvalidExportError
    from backend.src.sync import sync_service

    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_C)
    sync_service._acquire()
    try:
        code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", served.url)
    finally:
        sync_service._release()
    assert code == 1 and "busy" in err and "Nothing was imported" in err and received == []

    served.kept.state.error = InvalidExportError("This ZIP is not an Oura export.")
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", served.url)
    assert code == 1 and "was not imported: This ZIP is not an Oura export." in err

    served.kept.state.error = RuntimeError("disk I/O error")
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", served.url)
    assert code == 1 and "disk I/O error" in err and "cli import-retry" in err
    assert list(served.kept.files()) == [f"{SHA_C}.zip"]                # the service kept a copy for retry

    served.kept.state.error = None
    monkeypatch.setenv("CRACKED_OURA_MAX_UPLOAD_MB", "0.01")             # the service in this process reads it
    export.write_bytes(b"0" * 5_000_000)  # refused at its Content-Length while the CLI is still sending
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", served.url)
    assert code == 1 and "upload limit" in err and "Nothing was imported" in err
    assert "(CRACKED_OURA_MAX_UPLOAD_MB on the service sets the limit)" in err  # the 413 answer, not a lost one
    assert len(received) == 2


def test_import_signs_out_after_a_refused_upload(served, received, tmp_path, capsys, monkeypatch):
    from backend.src.ingestion.manager import InvalidExportError
    from backend.src.sync import sync_service

    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_C)

    def refused(*expected):
        code, _, err = import_cli(capsys, monkeypatch, str(export), "--password-stdin", "--url", served.url,
                                  stdin=PASSWORD + "\n")
        assert code == 1 and all(text in err for text in expected), err
        assert auth.auth_summary()["active_sessions"] == 0               # signed out again
        assert "Warning" not in err

    sync_service._acquire()
    try:
        refused("busy")                                                 # 409
    finally:
        sync_service._release()
    served.kept.state.error = InvalidExportError("This ZIP is not an Oura export.")
    refused("was not imported")                                         # 400
    served.kept.state.error = None
    monkeypatch.setenv("CRACKED_OURA_MAX_UPLOAD_MB", "0.01")
    export.write_bytes(b"0" * 5_000_000)
    refused("CRACKED_OURA_MAX_UPLOAD_MB on the service sets the limit")  # 413


def test_import_stops_at_once_when_the_export_cannot_be_read(served, received, tmp_path, capsys, monkeypatch):
    monkeypatch.delenv(auth.TOKEN_ENV)
    auth.set_password(PASSWORD)
    export = tmp_path / "export.zip"
    export.write_bytes(os.urandom(3 * 1024 * 1024))
    watch_export(monkeypatch, fail_after=1)                             # the second chunk's read fails
    started = time.monotonic()
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--password-stdin", "--url", served.url,
                              stdin=PASSWORD + "\n")
    assert code == 1
    assert "could not be read on this machine (Input/output error)" in err and "Nothing was imported" in err
    assert time.monotonic() - started < 30                              # not left waiting for an answer
    assert auth.auth_summary()["active_sessions"] == 0                   # signed out again
    assert received == []


def test_import_of_a_path_that_is_not_a_file_contacts_no_service(kept, closed_port, tmp_path, capsys, monkeypatch):
    url = f"http://127.0.0.1:{closed_port}"                           # never reached: the file is checked first
    for path in (tmp_path / "missing.zip", tmp_path):
        code, _, err = import_cli(capsys, monkeypatch, str(path), "--url", url)
        assert code == 1 and "is not a file" in err and "does not answer" not in err


def test_import_with_the_service_stopped_imports_nothing(kept, closed_port, tmp_path, capsys, monkeypatch):
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_A)
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", f"http://127.0.0.1:{closed_port}")
    assert code == 1 and "does not answer" in err and "Nothing was imported" in err
    assert kept.state.imported == []


def test_import_refuses_an_address_it_would_leak_credentials_to(kept, tmp_path, capsys, monkeypatch):
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_A)
    code, _, err = import_cli(capsys, monkeypatch, str(export), "--url", "http://192.0.2.10:27419")
    assert code == 1 and "unencrypted" in err
    assert kept.state.imported == []


def test_import_in_its_own_process_opens_no_database_and_imports_through_the_service(served, received, tmp_path):
    export = tmp_path / "export.zip"
    export.write_bytes(EXPORT_A)
    own = tmp_path / "cli-data"                                        # the child's data directory: never created
    child = dict(_child_env(own), CRACKED_OURA_API_TOKEN=TEST_TOKEN)
    done = subprocess.run([sys.executable, "-c", _NO_DATABASE, "import", str(export), "--url", served.url],
                          cwd=REPO_ROOT, env=child, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          timeout=120)
    assert done.returncode == 0, done.stderr
    assert received == [(EXPORT_A, "uploads")] and not own.exists()
