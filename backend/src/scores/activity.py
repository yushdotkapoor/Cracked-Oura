"""
Activity (design 3.8; amendment 2026-12-18 b): the day measures and the score's first three contributors,
meet_daily_targets, move_every_hour and stay_active, with equal weights. Training contributors are not built.

Two adapters give one minute map, {local minute start: (worn, active)}:
- Oura era (V1 only): an activity row's 60-s `met` and `class_5_min`; worn = class not 0, active = MET > 1.5;
- ring era: ring_activity_5min's bins, bit i of worn_mask / active_mask = minute i of the bin.
Then `measures` keeps the day's waking minutes (outside every sleep session of the era) and `score` reads a
{day: measures} map, so the baselines can look back. Times are local wall-clock, as stored.
"""

from __future__ import annotations

from datetime import date, datetime, timedelta
from statistics import median
from typing import Iterable, Optional

from . import constants as c
from .curves import band, baseline, half_up, knots
from .night import _json, _number, series, to_datetime

MINUTE = timedelta(minutes=1)
_CLASS_BIN = timedelta(minutes=5)
CONTRIBUTORS = tuple(c.ACTIVITY_WEIGHTS)


def oura_minutes(rows: Iterable[dict]) -> dict:
    """{minute: (worn, active)} of Oura activity rows (met every 60 s, class_5_min every 5 min); the first row
    holding a minute wins. A minute with no class is not worn."""
    out: dict = {}
    for row in rows:
        classes = series(row.get("class_5_min"))
        cmap = dict(classes)
        first = classes[0][0] if classes else None
        for t, met in series(row.get("met")):
            if t is None or t in out:
                continue
            cls = _number(cmap.get(first + (t - first) // _CLASS_BIN * _CLASS_BIN)) if first else None
            met = _number(met)
            out[t] = (bool(cls), met is not None and met > c.ACTIVITY_MET_ACTIVE)
    return out


def ring_minutes(rows: Iterable[dict]) -> dict:
    """{minute: (worn, active)} of ring_activity_5min rows (timestamp, worn_mask, active_mask)."""
    out = {}
    for row in rows:
        start = to_datetime(row["timestamp"])
        for i in range(5):
            out[start + i * MINUTE] = (bool(row["worn_mask"] >> i & 1), bool(row["active_mask"] >> i & 1))
    return out


def sessions(rows: Iterable[dict]) -> list:
    """[(start, end)] local bedtime windows of sleep_session rows; rows without both bounds are left out."""
    out = []
    for row in rows:
        start, end = to_datetime(row.get("bedtime_start")), to_datetime(row.get("bedtime_end"))
        if start and end:
            out.append((start, end))
    return out


def measures(day: date, minutes: dict, sleeps: list) -> dict:
    """
    The day's measures (3.8), local 00:00-24:00, on waking minutes (a minute starting outside every sleep
    session): worn and active minutes (active counts only when worn), eligible hours (>= 45 worn minutes), moved
    hours (eligible, with >= 2 consecutive active minutes in the hour), sedentary hours and validity (>= 600 worn).
    """
    lo = datetime.combine(day, datetime.min.time())
    hi = lo + timedelta(days=1)
    sleeps = [(s, e) for s, e in sleeps if s < hi and e > lo]
    kept = {}
    for i in range(24 * 60):
        t = lo + i * MINUTE
        if t in minutes and not any(s <= t < e for s, e in sleeps):
            worn, active = minutes[t]
            kept[t] = (worn, worn and active)
    worn_min = sum(w for w, _ in kept.values())
    active_min = sum(a for _, a in kept.values())
    eligible = moved = 0
    for hour in range(24):
        start = lo + timedelta(hours=hour)
        flags = [kept.get(start + i * MINUTE, (False, False)) for i in range(60)]
        if sum(w for w, _ in flags) < c.ACTIVITY_ELIGIBLE_WORN_MIN:
            continue
        eligible += 1
        run = longest = 0
        for _, active in flags:
            run = run + 1 if active else 0
            longest = max(longest, run)
        moved += longest >= c.ACTIVITY_MOVED_RUN_MIN
    return {"worn_min": worn_min, "active_min": active_min, "eligible_hours": eligible, "moved_hours": moved,
            "sedentary_hours": eligible - moved, "valid": worn_min >= c.ACTIVITY_VALID_WORN_MIN}


def _history(day: date, days: dict, key: str) -> list:
    """`key` of the valid days of D-60 ... D-1 in D's era."""
    era = days[day].get("era")
    out = []
    for back in range(1, c.BASELINE_DAYS + 1):
        m = days.get(day - timedelta(days=back))
        if m is not None and m["valid"] and m.get("era") == era:
            out.append(m[key])
    return out


def meet_daily_targets(day: date, days: dict) -> Optional[float]:
    """q = active minutes / the median of D-60 ... D-1's valid days (>= 7); knots 0.5 -> 0, 1.0 -> 100."""
    past = _history(day, days, "active_min")
    if len(past) < c.BASELINE_MIN_VALUES or median(past) == 0:
        return None
    return knots(days[day]["active_min"] / median(past), c.MEET_TARGETS_KNOTS)


def move_every_hour(day: date, days: dict) -> Optional[float]:
    """s = moved / eligible hours; knots 0.5 -> 0, 1.0 -> 100."""
    m = days[day]
    return None if not m["eligible_hours"] else knots(m["moved_hours"] / m["eligible_hours"], c.MOVE_EVERY_HOUR_KNOTS)


def stay_active(day: date, days: dict) -> Optional[float]:
    """d = (median60 - sedentary hours) / max(1.4826 x MAD60, 1 h); band(d)."""
    base = baseline(_history(day, days, "sedentary_hours"), c.ACTIVITY_SEDENTARY_FLOOR_H)
    return None if base is None else band((base.centre - days[day]["sedentary_hours"]) / base.spread)


def score(day: date, days: dict) -> tuple:
    """(score 0-100 or None, {contributor: 0-100 or None}), rounded half up; days is {day: measures + era}.
    None on a day that is not valid or lacks a required contributor."""
    m = days.get(day)
    if m is None or not m["valid"]:
        return None, {k: None for k in CONTRIBUTORS}
    values = {"stay_active": stay_active(day, days), "move_every_hour": move_every_hour(day, days),
              "meet_daily_targets": meet_daily_targets(day, days)}
    rounded = {k: None if v is None else half_up(v) for k, v in values.items()}
    if any(values[k] is None for k in c.ACTIVITY_REQUIRED):
        return None, rounded
    present = {k: v for k, v in values.items() if v is not None}
    total = sum(c.ACTIVITY_WEIGHTS[k] for k in present)
    return half_up(sum(c.ACTIVITY_WEIGHTS[k] * v for k, v in present.items()) / total), rounded


# --- Reading the database (sqlite3, read-only); era "oura" or "ring" ---

def _rows(conn, sql: str, args: tuple = ()) -> list:
    cursor = conn.execute(sql, args)
    names = [d[0] for d in cursor.description]
    return [dict(zip(names, row)) for row in cursor.fetchall()]


def days(conn, era: str, start: Optional[date] = None, end: Optional[date] = None) -> dict:
    """{day: measures + era} of one era's days in [start, end] (each bound optional): Oura's activity rows, or the
    ring's bins, with that era's sleep sessions (ring- ids are ring) removed."""
    ring = era == "ring"
    lo = (start or date.min).isoformat()
    hi = (end or date.max).isoformat()
    sleeps = sessions(_rows(conn, "SELECT bedtime_start, bedtime_end FROM sleep_session WHERE "
                                  f"{'' if ring else 'NOT '}substr(id, 1, 5) = 'ring-'"))
    if ring:
        rows = _rows(conn, "SELECT timestamp, worn_mask, active_mask FROM ring_activity_5min "
                           "WHERE substr(timestamp, 1, 10) BETWEEN ? AND ? ORDER BY timestamp", (lo, hi))
        minutes = ring_minutes(rows)
    else:
        rows = _rows(conn, "SELECT day, met, class_5_min FROM activity WHERE day BETWEEN ? AND ? ORDER BY day",
                     (lo, hi))
        minutes = oura_minutes({**r, "met": _json(r["met"]), "class_5_min": _json(r["class_5_min"])} for r in rows)
    found = sorted({t.date() for t in minutes})
    return {d: {**measures(d, minutes, sleeps), "era": era} for d in found
            if (start is None or d >= start) and (end is None or d <= end)}
