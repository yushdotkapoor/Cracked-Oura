"""
The data API: plain functions returning JSON-able dicts. app_view and app_detail (the phone's
/api/app/v1 screens) build on them.

    from backend.src import data_api
    data_api.get_day("latest")

Conventions:
- dates are "YYYY-MM-DD", local times "YYYY-MM-DDTHH:MM:SS" with no UTC offset (the export's
  times are already local wall-clock times; never convert them);
- metric values are in display units (see metric_catalog), null where there is no data;
- invalid arguments raise InvalidInput (a ValueError, HTTP 400), nothing found raises NotFound
  (a LookupError, HTTP 404). An empty database gives empty results, not errors.

Day convention (Oura's): sleep, readiness and night metrics belong to the day you wake up,
activity to the calendar day; a tag logged on the evening of D affects the night of D+1.
"""
from __future__ import annotations

import json
import math
import re
from datetime import date, datetime, timedelta
from typing import Any, List, Optional, Sequence, Tuple, Union

import pandas as pd
from sqlalchemy import text
from sqlalchemy.engine import Connection, Engine

from . import energy, health, metric_catalog, own_scores
from .metric_catalog import RESILIENCE_LEVELS, SHARED, data_range, load_daily, load_tag_events
from .ring.db import sql_datetime
from .ring.intervals import first_cutover_local

CATEGORIES = ["sleep", "readiness", "activity", "night", "body", "stress"]
MIN_DAY = date(1970, 1, 1)
MAX_DAY = date(2100, 12, 31)

# Tables whose rows make a day "a day with data" (for `latest`, prev_day/next_day and 404s).
DAY_TABLES = ("sleep", "readiness", "activity", "sleep_session", "resilience", "workout")
NIGHT_TABLES = ("sleep_session",)

# Oura's 5-minute hypnogram codes.
STAGES = {1: "deep", 2: "light", 3: "rem", 4: "awake"}

DateLike = Union[date, datetime, str, None]


class InvalidInput(ValueError):
    """An argument is malformed or out of range (HTTP 400)."""

    status_code = 400


class NotFound(LookupError):
    """There is no data for the request (HTTP 404)."""

    status_code = 404


def _engine() -> Engine:
    return metric_catalog._engine()


# --- Parsing and formatting -------------------------------------------------------------------

_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_LOCAL_TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}")


def _clip(value: Any, limit: int = 40) -> str:
    s = str(value)
    return s if len(s) <= limit else s[: limit - 3] + "..."


def parse_day(value: DateLike, name: str = "day") -> date:
    """A date from a `date`/`datetime` or a 'YYYY-MM-DD' string, else InvalidInput."""
    if isinstance(value, datetime):
        day = value.date()
    elif isinstance(value, date):
        day = value
    else:
        raw = "" if value is None else str(value).strip()
        if not _DATE_RE.match(raw):
            raise InvalidInput(f"Invalid {name} '{_clip(raw)}': use YYYY-MM-DD.")
        try:
            day = date.fromisoformat(raw)
        except ValueError:
            raise InvalidInput(f"Invalid {name} '{_clip(raw)}': not a real date.") from None
    if not MIN_DAY <= day <= MAX_DAY:
        raise InvalidInput(f"{name} must be between {MIN_DAY} and {MAX_DAY}.")
    return day


def _iso_day(value: Any) -> Optional[str]:
    if value is None:
        return None
    if isinstance(value, (date, datetime)):
        return value.strftime("%Y-%m-%d")
    s = str(value)
    return s[:10] if _DATE_RE.match(s[:10]) else None


def local_time(value: Any) -> Optional[str]:
    """'YYYY-MM-DDTHH:MM:SS' wall-clock time from a stored datetime or ISO string (offset dropped)."""
    if value is None or value is pd.NaT:
        return None
    if isinstance(value, datetime):  # includes pandas Timestamps
        return value.strftime("%Y-%m-%dT%H:%M:%S")
    s = str(value).strip()
    if _LOCAL_TS_RE.match(s):
        return f"{s[:10]}T{s[11:19]}"
    try:
        return datetime.fromisoformat(s).strftime("%Y-%m-%dT%H:%M:%S")
    except ValueError:
        return None


def _num(value: Any) -> Union[int, float, None]:
    """A JSON-safe number (int stays int), or None for missing/NaN/non-numeric values."""
    if value is None or isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    try:
        f = float(value)
    except (TypeError, ValueError):
        return None
    return None if math.isnan(f) or math.isinf(f) else f


def _float(value: Any) -> Optional[float]:
    n = _num(value)
    return None if n is None else float(n)


def _int(value: Any) -> Optional[int]:
    n = _num(value)
    return None if n is None else int(round(n))


def _json(value: Any) -> Any:
    if isinstance(value, (bytes, bytearray)):
        value = value.decode("utf-8", errors="replace")
    if isinstance(value, str):
        try:
            return json.loads(value)
        except ValueError:
            return None
    return value


# --- Queries -----------------------------------------------------------------------------------


# A day on which a registered ring recorded heart rate is a day with data even when no bedtime window
# was detected (so no sleep_session row exists). These lookups walk heart_rate in primary-key order and
# stop at the first ring row. With no ring registered they are never run and every answer is unchanged.
_RING_HR_LAST = text(
    "SELECT timestamp FROM heart_rate WHERE timestamp >= :c AND ring_id IS NOT NULL "
    "ORDER BY timestamp DESC LIMIT 1"
)
_RING_HR_ON = text(
    "SELECT EXISTS (SELECT 1 FROM heart_rate WHERE timestamp >= :d0 AND timestamp < :d1 AND ring_id IS NOT NULL)"
)
_RING_HR_BEFORE = text(
    "SELECT timestamp FROM heart_rate WHERE timestamp >= :c AND timestamp < :d0 AND ring_id IS NOT NULL "
    "ORDER BY timestamp DESC LIMIT 1"
)
_RING_HR_AFTER = text(
    "SELECT timestamp FROM heart_rate WHERE timestamp >= :d1 AND ring_id IS NOT NULL "
    "ORDER BY timestamp ASC LIMIT 1"
)


def _ring_cutover(conn: Connection, tables: Sequence[str]) -> Optional[str]:
    """The earliest ring cutover as stored text, only for the day tables and only when a ring has one."""
    if tuple(tables) != DAY_TABLES:
        return None
    cutover = first_cutover_local(conn)
    return sql_datetime(cutover) if cutover is not None else None


def _day_bounds(day: date) -> Tuple[str, str]:
    start = datetime(day.year, day.month, day.day)
    return sql_datetime(start), sql_datetime(start + timedelta(days=1))


def _later(a: Optional[str], b: Optional[str]) -> Optional[str]:
    return max((x for x in (a, b) if x), default=None)


def _earlier(a: Optional[str], b: Optional[str]) -> Optional[str]:
    return min((x for x in (a, b) if x), default=None)


def _last_day(conn: Connection, tables: Sequence[str]) -> Optional[date]:
    union = " UNION ALL ".join(f"SELECT MAX(day) AS d FROM {t}" for t in tables)
    value = conn.execute(text(f"SELECT MAX(d) FROM ({union})")).scalar()
    s = _iso_day(value)
    cutover = _ring_cutover(conn, tables)
    if cutover is not None:
        s = _later(s, _iso_day(conn.execute(_RING_HR_LAST, {"c": cutover}).scalar()))
    return date.fromisoformat(s) if s else None


def _has_day(conn: Connection, day: date, tables: Sequence[str]) -> bool:
    exists = " OR ".join(f"EXISTS (SELECT 1 FROM {t} WHERE day = :d)" for t in tables)
    if conn.execute(text(f"SELECT {exists}"), {"d": day.isoformat()}).scalar():
        return True
    if _ring_cutover(conn, tables) is None:
        return False
    d0, d1 = _day_bounds(day)
    return bool(conn.execute(_RING_HR_ON, {"d0": d0, "d1": d1}).scalar())


def _neighbours(conn: Connection, day: date, tables: Sequence[str]) -> Tuple[Optional[str], Optional[str]]:
    """The nearest days before and after `day` that have data in `tables` (index-only lookups)."""
    before = " UNION ALL ".join(f"SELECT MAX(day) AS d FROM {t} WHERE day < :d" for t in tables)
    after = " UNION ALL ".join(f"SELECT MIN(day) AS d FROM {t} WHERE day > :d" for t in tables)
    row = conn.execute(
        text(f"SELECT (SELECT MAX(d) FROM ({before})), (SELECT MIN(d) FROM ({after}))"), {"d": day.isoformat()}
    ).fetchone()
    prev_day, next_day = _iso_day(row[0]), _iso_day(row[1])
    cutover = _ring_cutover(conn, tables)
    if cutover is not None:
        d0, d1 = _day_bounds(day)
        prev_day = _later(prev_day, _iso_day(conn.execute(_RING_HR_BEFORE, {"c": cutover, "d0": d0}).scalar()))
        next_day = _earlier(next_day, _iso_day(conn.execute(_RING_HR_AFTER, {"d1": d1}).scalar()))
    return prev_day, next_day


def _resolve_day(conn: Connection, day: DateLike, tables: Sequence[str], what: str) -> date:
    if isinstance(day, str) and day.strip().lower() == "latest":
        last = _last_day(conn, tables)
        if last is None:
            raise NotFound(f"No {what} yet: import or sync your Oura data first.")
        return last
    d = parse_day(day)
    if not _has_day(conn, d, tables):
        raise NotFound(f"No {what} for {d.isoformat()}.")
    return d


def _main_session(sessions: List[dict]) -> Optional[int]:
    """Index of the main night: the long_sleep session with the most sleep (any type if there is no long_sleep)."""
    best, best_key = None, None
    for i, s in enumerate(sessions):
        # A ring session ranks by time in bed (its sleep amount is an estimate that may be missing).
        ring = str(s.get("id") or "").startswith("ring-")
        amount = _num(s.get("time_in_bed" if ring else "total_sleep_duration")) or 0
        key = (0 if s.get("type") == "long_sleep" else 1, -amount)
        if best_key is None or key < best_key:
            best, best_key = i, key
    return best


# --- Endpoints ---------------------------------------------------------------------------------


def metrics_overview() -> dict:
    """The metric catalogue, the categories and the range of days with data."""
    metrics = [
        {
            "id": m.id, "label": m.label, "unit": m.unit, "category": m.category,
            "higher_is_better": m.higher_is_better, "decimals": m.decimals, "description": m.description,
            "kind": m.kind,
        }
        for m in SHARED.values()
    ]
    rng = data_range(_engine())
    return {
        "metrics": metrics,
        "categories": list(CATEGORIES),
        "data_range": {"first": rng[0].isoformat(), "last": rng[1].isoformat()} if rng else None,
    }


def _contributors(category: str, raw: Any) -> List[dict]:
    data = _json(raw)
    if not isinstance(data, dict):
        return []
    known = [m for m in SHARED.values() if m.category == category and m.json_key]
    out, seen = [], set()
    for m in known:
        if m.json_key in data:
            seen.add(m.json_key)
            out.append({"key": m.json_key, "label": m.label.replace(" (contributor)", ""),
                        "value": _num(data[m.json_key]), "id": m.id})
    for key in sorted(k for k in data if k not in seen):
        out.append({"key": key, "label": str(key).replace("_", " ").capitalize(), "value": _num(data[key]),
                    "id": None})
    return out


def _tag_dict(row: Any) -> dict:
    return {
        "id": row.id, "code": row.code, "label": row.label,
        "start_time": local_time(row.start_time), "end_time": local_time(row.end_time),
    }


def get_day(day: DateLike) -> dict:
    """Everything about one day (`day` = YYYY-MM-DD or 'latest')."""
    engine = _engine()
    with engine.connect() as conn:
        d = _resolve_day(conn, day, DAY_TABLES, "data")
        prev_day, next_day = _neighbours(conn, d, DAY_TABLES)
        params = {"d": d.isoformat()}
        sleep = conn.execute(text("SELECT score, contributors FROM sleep WHERE day = :d"), params).fetchone()
        readiness = conn.execute(
            text("SELECT score, contributors, temperature_deviation FROM readiness WHERE day = :d"), params
        ).fetchone()
        activity = conn.execute(text("SELECT score, contributors FROM activity WHERE day = :d"), params).fetchone()
        sessions = [dict(r) for r in conn.execute(text(
            "SELECT id, type, bedtime_start, bedtime_end, start_time, end_time, total_sleep_duration, "
            "deep_sleep_duration, rem_sleep_duration, light_sleep_duration, awake_time, time_in_bed, efficiency, "
            "latency "
            "FROM sleep_session WHERE day = :d "
            "ORDER BY COALESCE(bedtime_start, start_time) IS NULL, COALESCE(bedtime_start, start_time), id"
        ), params).mappings()]
        workouts = conn.execute(text(
            "SELECT id, activity, intensity, start_time, end_time, calories, distance FROM workout "
            "WHERE day = :d ORDER BY start_time IS NULL, start_time, id"
        ), params).fetchall()
        level = conn.execute(text("SELECT level FROM resilience WHERE day = :d"), params).scalar()

        own_scores_block = own_scores.block(conn, d)
        own_energy_block = energy.block(conn, d)
        if own_energy_block and own_energy_block["workouts"]:  # one of Apple Health's is shown as that one
            own_energy_block["workouts"] = health.without_same(conn, d, own_energy_block["workouts"])
        health_block = health.block(conn, d)

    row = load_daily(list(SHARED), d, d, engine=engine).iloc[0]
    metrics = {metric_id: _float(row[metric_id]) for metric_id in SHARED}

    night = None
    main = _main_session(sessions)
    if main is not None:
        s = sessions[main]
        night = {
            "session_id": s["id"],
            "bedtime_start": local_time(s["bedtime_start"] or s["start_time"]),
            "bedtime_end": local_time(s["bedtime_end"] or s["end_time"]),
            "total_sleep_s": _int(s["total_sleep_duration"]),
            "deep_s": _int(s["deep_sleep_duration"]),
            "rem_s": _int(s["rem_sleep_duration"]),
            "light_s": _int(s["light_sleep_duration"]),
            "awake_s": _int(s["awake_time"]),
            "efficiency": _num(s["efficiency"]),
            "latency_s": _int(s["latency"]),
        }

    tags = load_tag_events(d - timedelta(days=1), d, engine=engine)
    resilience = str(level).strip().lower() if level is not None else None

    return {
        "day": d.isoformat(),
        "prev_day": prev_day,
        "next_day": next_day,
        "scores": {
            "sleep": {"score": _int(sleep.score) if sleep else None,
                      "contributors": _contributors("sleep", sleep.contributors) if sleep else []},
            "readiness": {"score": _int(readiness.score) if readiness else None,
                          "contributors": _contributors("readiness", readiness.contributors) if readiness else [],
                          "temperature_deviation": _float(readiness.temperature_deviation) if readiness else None},
            "activity": {"score": _int(activity.score) if activity else None,
                         "contributors": _contributors("activity", activity.contributors) if activity else []},
        },
        "own_scores": own_scores_block,
        "own_energy": own_energy_block,
        "health": health_block,
        "metrics": metrics,
        "night": night,
        "tags": [_tag_dict(t) for t in tags.itertuples() if t.day == d],
        "night_tags": [_tag_dict(t) for t in tags.itertuples() if t.night_day == d],
        "workouts": [
            {"id": w.id, "activity": w.activity, "intensity": w.intensity, "start_time": local_time(w.start_time),
             "end_time": local_time(w.end_time), "calories": _float(w.calories), "distance": _float(w.distance)}
            for w in workouts
        ],
        "resilience": resilience if resilience in RESILIENCE_LEVELS else None,
    }


def _sequence(raw: Any) -> List[Tuple[str, Any]]:
    """(local time, raw value) pairs from a stored sequence: [{timestamp, value}] or {interval, items, timestamp}."""
    data = _json(raw)
    out: List[Tuple[str, Any]] = []
    if isinstance(data, dict) and isinstance(data.get("items"), list):
        start = local_time(data.get("timestamp"))
        interval = _num(data.get("interval"))
        if start is None or not interval:
            return out
        t0 = datetime.fromisoformat(start)
        for i, value in enumerate(data["items"]):
            out.append(((t0 + timedelta(seconds=i * interval)).strftime("%Y-%m-%dT%H:%M:%S"), value))
        return out
    if not isinstance(data, list):
        return out
    for item in data:
        if isinstance(item, dict):
            t = local_time(item.get("timestamp"))
            if t is not None:
                out.append((t, item.get("value")))
    return out


def _hypnogram(five_min: Any, thirty_sec: Any) -> List[dict]:
    points = _sequence(five_min)
    if not points:
        points = _sequence(thirty_sec)[::10]  # 30-second phases -> one per 5 minutes
    out = []
    for t, value in points:
        code = _int(value)
        if code in STAGES:
            out.append({"t": t, "stage": STAGES[code]})
    return out


def _values(raw: Any) -> List[dict]:
    return [{"t": t, "v": _float(v)} for t, v in _sequence(raw)]


def get_night(day: DateLike) -> dict:
    """Every sleep session that ends on `day`, with 5-minute detail."""
    engine = _engine()
    with engine.connect() as conn:
        d = _resolve_day(conn, day, NIGHT_TABLES, "sleep data")
        prev_day, next_day = _neighbours(conn, d, NIGHT_TABLES)
        rows = [dict(r) for r in conn.execute(text(
            "SELECT id, type, bedtime_start, bedtime_end, start_time, end_time, total_sleep_duration, "
            "deep_sleep_duration, rem_sleep_duration, light_sleep_duration, awake_time, time_in_bed, efficiency, "
            "latency, average_hrv, average_heart_rate, lowest_heart_rate, average_breath, restless_periods, "
            "sleep_phase_5_min, sleep_phase_30_sec, hr_data, hrv_data, movement_30_sec "
            "FROM sleep_session WHERE day = :d "
            "ORDER BY COALESCE(bedtime_start, start_time) IS NULL, COALESCE(bedtime_start, start_time), id"
        ), {"d": d.isoformat()}).mappings()]

    main = _main_session(rows)
    sessions = []
    for i, s in enumerate(rows):
        sessions.append({
            "id": s["id"],
            "type": s["type"],
            "is_main": i == main,
            "bedtime_start": local_time(s["bedtime_start"] or s["start_time"]),
            "bedtime_end": local_time(s["bedtime_end"] or s["end_time"]),
            "summary": {
                "total_sleep_s": _int(s["total_sleep_duration"]),
                "deep_s": _int(s["deep_sleep_duration"]),
                "rem_s": _int(s["rem_sleep_duration"]),
                "light_s": _int(s["light_sleep_duration"]),
                "awake_s": _int(s["awake_time"]),
                "time_in_bed_s": _int(s["time_in_bed"]),
                "efficiency": _num(s["efficiency"]),
                "latency_s": _int(s["latency"]),
                "average_hrv": _float(s["average_hrv"]),
                "average_heart_rate": _float(s["average_heart_rate"]),
                "lowest_heart_rate": _float(s["lowest_heart_rate"]),
                "average_breath": _float(s["average_breath"]),
                "restless_periods": _int(s["restless_periods"]),
            },
            "hypnogram": _hypnogram(s["sleep_phase_5_min"], s["sleep_phase_30_sec"]),
            "heart_rate": _values(s["hr_data"]),
            "hrv": _values(s["hrv_data"]),
            "movement": _values(s["movement_30_sec"]),
        })
    return {"day": d.isoformat(), "prev_day": prev_day, "next_day": next_day, "sessions": sessions}
