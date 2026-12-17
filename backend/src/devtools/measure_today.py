"""
`cli app measure-today`: the size and speed of GET /api/app/v1/today on the owner's own data directory.

It calls the route's function in this process, for the latest day and a few earlier ones, and prints counts,
sizes and times only: no health value, and no date but the day labels.

Read-only: paths.READ_ONLY is set before the database module is loaded, so nothing in the data directory is
created or chmodded, and every connection is opened with mode=ro&immutable=1 (database.py). SQLite then takes no
lock at all, so the service's uploads never wait for this command. In exchange it does not notice a write made
while it reads: the database's signature is compared at the end, and a change is reported.

The three kinds of call, per day:
- cold: the snapshot cache is dropped (insights.invalidate_cache) and the database connections are closed.
- warm: the same call again, three times.
- new write: the cached snapshot's key (insights/data.py _db_signature: the file's mtime and size) is replaced
  in memory, so the next call finds a key that differs from the file's, as after an upload, and rebuilds through
  the same comparison. The connections are closed, because a write also empties SQLite's page cache.
The first cold call also pays for the process's first queries. The operating system's file cache is not dropped.
"""

from __future__ import annotations

import json
import os
import platform
import sys
import time
from datetime import date, timedelta
from typing import List, Tuple

from backend.src import paths

DAYS_BACK = (1, 30, 180)
WARM_CALLS = 3
COLUMNS = ("DAY", "BYTES", "SECTIONS", "TILES", "COLD_MS")
COLUMNS += tuple(f"WARM{n}_MS" for n in range(1, WARM_CALLS + 1)) + ("NEW_WRITE_MS",)
NOT_A_DATA_DIR = (
    "this is not a Cracked Oura data directory: it has no oura_database.db that is a SQLite database. "
    "Check CRACKED_OURA_DATA_DIR (unset, the default directory is used). Nothing was created."
)
CHANGED = (
    "the database changed during the measurement (an upload or an import), so these times are not "
    "reliable. Run the command again."
)
# A transaction still open in the service can have written part of its pages: a read then fails although the
# file's signature stays the same, so every failure text gives this advice too.
OR_A_WRITE = "or a write was in progress; run it again."


class Refused(Exception):
    """The command cannot measure; the message is safe to show."""


def _check_data_dir() -> None:
    try:
        path = paths.get_user_data_dir() / "oura_database.db"
        ok = path.is_file() and path.open("rb").read(16) == b"SQLite format 3\0"
    except OSError:
        ok = False
    if not ok:
        raise Refused(NOT_A_DATA_DIR)


def _check_tables() -> None:
    """Refuses another program's SQLite file. Every start of the server creates these tables."""
    from backend.src import data_api
    from backend.src.ring import db

    conn = db.connect()  # read-only here, like every connection of this command
    try:
        found = {name for name, in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    finally:
        conn.close()
    if not found.issuperset(data_api.DAY_TABLES):
        raise Refused(NOT_A_DATA_DIR)


def _call(day: str) -> Tuple[int, bytes, float]:
    """One call of the route's own function: (status, body, milliseconds)."""
    from starlette.requests import Request

    from backend.src.api import app_routes

    request = Request({"type": "http", "query_string": f"day={day}".encode("ascii")})
    start = time.perf_counter()
    response = app_routes.get_today(request)
    return response.status_code, response.body, (time.perf_counter() - start) * 1000


def _measure(day: str) -> Tuple[List[str], str]:
    """The table row for `day`, and the date it resolved to."""
    from backend.src import insights
    from backend.src.database import engine
    from backend.src.insights import data

    insights.invalidate_cache()
    engine.dispose()
    calls = [_call(day) for _ in range(1 + WARM_CALLS)]
    if calls[0][0] == 200:
        data._snapshot.signature = None  # the "new write": no file has this key
        engine.dispose()
        calls.append(_call(day))
    statuses = {status for status, _, _ in calls}
    if statuses == {404} and day == "latest":
        raise Refused("there is no data in this database yet.")
    if 500 in statuses:  # the route logs this one, and only this one
        raise Refused(
            f"the Today screen failed on this data (the log line above says where), {OR_A_WRITE}"
        )
    if statuses != {200}:
        codes = ", ".join(str(status) for status in sorted(statuses - {200}))
        raise Refused(f"the Today screen refused a day (HTTP {codes}), {OR_A_WRITE}")
    raw = calls[0][1]
    body = json.loads(raw)
    tiles = next(s["items"] for s in body["sections"] if s["kind"] == "tiles")
    counts = [len(raw), len(body["sections"]), len(tiles)]
    row = [day, *map(str, counts), *(f"{ms:.0f}" for _, _, ms in calls)]
    return row, body["day"]


def _earlier_days(latest: str) -> List[str]:
    """For each of DAYS_BACK, the nearest day with data at least that many days before `latest`."""
    from backend.src import data_api
    from backend.src.database import engine

    last, days = date.fromisoformat(latest), []
    with engine.connect() as conn:
        for back in DAYS_BACK:
            before = last - timedelta(days=back - 1)
            day, _ = data_api._neighbours(conn, before, data_api.DAY_TABLES)
            if day is not None and day not in days:
                days.append(day)
    return days


def run() -> None:
    """
    Prints the measurement. Raises nothing but Refused: another exception's message or traceback could hold a
    health value, so only its class is kept.
    """
    paths.READ_ONLY = True
    try:
        _run()
    except Refused:
        raise
    except Exception as e:
        name = e.__class__.__name__
        raise Refused(f"the measurement failed ({name}), {OR_A_WRITE}") from None


def _run() -> None:
    _check_data_dir()
    from backend.src import database
    from backend.src.insights import data

    if database.READ_ONLY_URI is None:
        raise Refused("the database is already open for writing in this process.")
    _check_tables()
    import pandas

    print(f"Python {platform.python_version()}, pandas {pandas.__version__}")
    before = data._db_signature()
    try:
        row, latest = _measure("latest")
        rows = [COLUMNS, row]
        rows += [_measure(day)[0] for day in _earlier_days(latest)]
    except Exception:
        if data._db_signature() != before:  # a read across a write can fail anywhere
            raise Refused(CHANGED) from None
        raise
    widths = [max(len(row[i]) for row in rows) for i in range(len(COLUMNS))]
    for row in rows:
        print("  ".join(cell.rjust(width) for cell, width in zip(row, widths)))
    wal = database.DB_PATH + "-wal"
    if os.path.exists(wal) and os.path.getsize(wal):
        print("Note: rows still in the -wal file were not read.", file=sys.stderr)
    if data._db_signature() != before:
        raise Refused(CHANGED)
