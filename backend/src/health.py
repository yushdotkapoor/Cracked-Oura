"""
Apple Health's steps and workouts (HEALTH-1), as the owner's phone reads and sends them to POST /api/ring/v1/health.

They live in tables of their own (health_steps, health_workout), which no score, score input, insight or check reads. Only
the screens show them, labelled, where Oura's own are missing.

A body is version 1 of a window of whole local days, the phone's today last:

    {"v": 1, "first": "2026-12-11", "last": "2026-12-24",
     "steps": [{"day": "2026-12-11", "count": 8123}, ...],
     "workouts": [{"id": "<uuid>", "type": "running", "start": "2026-12-12T07:30:00", "seconds": 1800,
                   "kcal": 300, "m": 5000}, ...]}

- `steps` or `workouts` may be left out: what is stored stays then. The app leaves out steps when Health returned none,
  which can mean that they may not be read, and sends nothing at all when workouts are missing too. One that is sent replaces that kind's rows of the window's days, and no others: a corrected or deleted entry
  follows, and the same body twice leaves the same rows.
- `last` was not over when it was sent, so its count is kept as `so_far`: never part of a usual range or compared with
  one. A later window that holds the day makes it whole.
- `start` is the local wall-clock time, as every time in this database; `kcal` and `m` only when Health has them.
"""
from __future__ import annotations

import json
import re
import sqlite3
from datetime import date, datetime, timedelta
from typing import Any, Dict, Iterable, List, NamedTuple, Optional, Tuple

from sqlalchemy import text
from sqlalchemy.engine import Connection

from .ring import db
from .ring.errors import RingError

VERSION = 1
MAX_BYTES = 524_288
MAX_DAYS = 90
MAX_WORKOUTS = 2_000
MAX_STEPS = 1_000_000  # a day
MAX_SECONDS = 172_800  # a workout: two days
MAX_AMOUNT = 1_000_000  # kcal or metres
_UUID_RE = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
_TYPE_RE = re.compile(r"[a-z][a-z_]{0,39}")
_START_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}", re.ASCII)


class Window(NamedTuple):
    first: date
    last: date
    steps: Optional[List[Tuple[date, int]]]
    workouts: Optional[List[Dict[str, Any]]]


# --- The body ------------------------------------------------------------------------------------------------------

def _need(ok: bool) -> None:
    if not ok:
        raise ValueError("not a Health window")


def _is_int(value: Any, low: int, high: int) -> bool:
    return type(value) is int and low <= value <= high  # type(): a bool is an int to isinstance


def _day(value: Any) -> date:
    _need(isinstance(value, str) and len(value) == 10 and value.isascii())
    day = date.fromisoformat(value)
    _need(day.isoformat() == value)
    return day


def _workout(value: Any) -> Dict[str, Any]:
    _need(isinstance(value, dict) and {"id", "type", "start", "seconds"} <= set(value)
          and set(value) <= {"id", "type", "start", "seconds", "kcal", "m"})
    _need(isinstance(value["id"], str) and _UUID_RE.fullmatch(value["id"]) is not None)
    _need(isinstance(value["type"], str) and _TYPE_RE.fullmatch(value["type"]) is not None)
    _need(isinstance(value["start"], str) and _START_RE.fullmatch(value["start"]) is not None)
    _need(_is_int(value["seconds"], 1, MAX_SECONDS))
    _need(all(_is_int(value[k], 0, MAX_AMOUNT) for k in ("kcal", "m") if k in value))
    start = datetime.fromisoformat(value["start"])
    return {"id": value["id"], "activity": value["type"], "start": start,
            "end": start + timedelta(seconds=value["seconds"]), "calories": value.get("kcal"),
            "distance": value.get("m")}


def parse(body: bytes, today: date) -> Window:
    """The window in a body. ValueError, which never says what was wrong, when any part does not fit. `today` is the
    server's: a phone can be a time zone, so a day, ahead of it."""
    try:
        data = json.loads(body)
        _need(isinstance(data, dict) and {"v", "first", "last"} < set(data)
              and set(data) <= {"v", "first", "last", "steps", "workouts"} and _is_int(data["v"], VERSION, VERSION))
        first, last = _day(data["first"]), _day(data["last"])
        _need(first.year >= 1000)  # db.sql_datetime writes no earlier year
        _need(0 <= (last - first).days < MAX_DAYS and last <= today + timedelta(days=1))
        steps = workouts = None
        if "steps" in data:
            _need(isinstance(data["steps"], list) and len(data["steps"]) <= MAX_DAYS)
            _need(all(isinstance(s, dict) and set(s) == {"day", "count"} and _is_int(s["count"], 0, MAX_STEPS)
                      for s in data["steps"]))
            steps = [(_day(s["day"]), s["count"]) for s in data["steps"]]
            _need(len({day for day, _ in steps}) == len(steps) and all(first <= day <= last for day, _ in steps))
        if "workouts" in data:
            _need(isinstance(data["workouts"], list) and len(data["workouts"]) <= MAX_WORKOUTS)
            workouts = [_workout(w) for w in data["workouts"]]
            _need(len({w["id"] for w in workouts}) == len(workouts)
                  and all(first <= w["start"].date() <= last for w in workouts))
    except (ValueError, RecursionError, OverflowError):
        raise ValueError("not a Health window") from None
    return Window(first, last, steps, workouts)


# --- Writing -------------------------------------------------------------------------------------------------------

def store(body: bytes) -> None:
    """Replaces the window's days. RingError 400 `bad_body` when the body does not fit, 503 `busy` when the database
    stays locked; nothing is changed then."""
    try:
        window = parse(body, date.today())
    except ValueError:
        raise RingError(400, "bad_body") from None
    span = (window.first.isoformat(), window.last.isoformat())
    conn = db.connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        if window.steps is not None:
            conn.execute("DELETE FROM health_steps WHERE day BETWEEN ? AND ?", span)
            conn.executemany("INSERT INTO health_steps (day, steps, so_far) VALUES (?, ?, ?)",
                             [(day.isoformat(), *((None, n) if day == window.last else (n, None)))
                              for day, n in window.steps])
        if window.workouts is not None:
            conn.execute("DELETE FROM health_workout WHERE day BETWEEN ? AND ?", span)
            # OR REPLACE: a workout whose day changed (its time was corrected) may still be on a day before the window.
            conn.executemany(
                "INSERT OR REPLACE INTO health_workout (id, day, start_time, end_time, activity, calories, distance) "
                "VALUES (?, ?, ?, ?, ?, ?, ?)",
                [(w["id"], w["start"].date().isoformat(), db.sql_datetime(w["start"]), db.sql_datetime(w["end"]),
                  w["activity"], w["calories"], w["distance"]) for w in window.workouts])
        conn.execute("COMMIT")
    except sqlite3.OperationalError as e:
        if db.is_lock_error(e):
            raise RingError(503, "busy") from None
        raise
    finally:
        conn.close()  # rolls back what was not committed


def counts() -> Dict[str, int]:
    """How many days of steps and how many workouts are stored."""
    conn = db.connect()
    try:
        return {name: conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]
                for name, table in (("days", "health_steps"), ("workouts", "health_workout"))}
    finally:
        conn.close()


def delete() -> None:
    """Deletes everything the phone sent from Apple Health."""
    conn = db.connect()
    try:
        conn.execute("PRAGMA secure_delete = ON")  # the freed pages are overwritten, not only unlinked
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("DELETE FROM health_steps")
        conn.execute("DELETE FROM health_workout")
        conn.execute("COMMIT")
    finally:
        conn.close()


# --- Reading, for the screens --------------------------------------------------------------------------------------

def same_workout(a: Tuple[datetime, datetime], b: Tuple[datetime, datetime]) -> bool:
    """Whether two (start, end) overlap by at least half of the shorter one."""
    overlap = min(a[1], b[1]) - max(a[0], b[0])
    return overlap > timedelta(0) and 2 * overlap >= min(a[1] - a[0], b[1] - b[0])


def _spans(rows: Iterable[tuple]) -> List[Tuple[datetime, datetime]]:
    return [(datetime.fromisoformat(str(a)), datetime.fromisoformat(str(b))) for a, b in rows if a and b]


def _around(day: date) -> Dict[str, str]:
    """A day either side, so that a workout across midnight meets its counterpart."""
    return {"a": (day - timedelta(days=1)).isoformat(), "b": (day + timedelta(days=1)).isoformat()}


def without_same(conn: Connection, day: date, workouts: List[dict]) -> List[dict]:
    """`workouts` of `day` ({start_time, end_time, ...}, local ISO text) without those that are one of Health's."""
    health = _spans(conn.execute(text(
        "SELECT start_time, end_time FROM health_workout WHERE day BETWEEN :a AND :b"), _around(day)))
    return [w for w in workouts if not any(
        same_workout(span, h) for span in _spans([(w["start_time"], w["end_time"])]) for h in health)]


def so_far(day: date) -> Optional[int]:
    """The count of a `day` that was not over when it was sent, else None."""
    conn = db.connect()
    try:
        row = conn.execute("SELECT so_far FROM health_steps WHERE day = ? AND steps IS NULL", (day.isoformat(),)).fetchone()
        return row and row[0]
    finally:
        conn.close()


def block(conn: Connection, day: date) -> Optional[dict]:
    """get_day's health: {steps, so_far, workouts} of `day`, or None when the phone sent nothing for it. `so_far`: the
    count is of a part of the day. A workout that is also one of Oura's is left out."""
    row = conn.execute(text("SELECT steps, so_far FROM health_steps WHERE day = :d"), {"d": day.isoformat()}).fetchone()
    found = conn.execute(text(
        "SELECT activity, start_time, end_time, calories, distance FROM health_workout WHERE day = :d "
        "ORDER BY start_time, id"), {"d": day.isoformat()}).fetchall()
    if row is None and not found:
        return None
    oura = _spans(conn.execute(text("SELECT start_time, end_time FROM workout WHERE day BETWEEN :a AND :b"),
                               _around(day)))
    workouts = []
    for w in found:
        span = _spans([(w.start_time, w.end_time)])[0]
        if not any(same_workout(span, o) for o in oura):
            workouts.append({"activity": w.activity, "start_time": span[0].isoformat(), "end_time": span[1].isoformat(),
                             "calories": w.calories, "distance": w.distance})
    steps, so_far = row or (None, None)
    return {"steps": so_far if steps is None else steps, "so_far": steps is None and so_far is not None,
            "workouts": workouts}
