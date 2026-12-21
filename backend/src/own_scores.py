"""
Our own sleep and readiness scores (the scores package, SCORE_VERSION), computed on read from the ring's main nights and
never stored. Two readers:

- `load` behind the catalogue's pseudo-table "own" (metric_catalog.OWN_TABLE), for the own baselines and history;
- `block`, get_day's `own_scores`: per component a score, its contributors, and why it is missing or calibrating.

Only ring-era days score (a ring main night; no backfill). The baselines reach back into the nights before, of the
same era except HRV (the scores package decides). The owner shows each component with `cli own-scores show`;
until then `block` gives it as null. The setting is read on every call, so a change applies at once.
"""
from __future__ import annotations

import math
import sqlite3
from datetime import date, timedelta
from typing import Dict, Iterable, Optional

import pandas as pd
from sqlalchemy.engine import Connection

from . import scores
from .devtools.score_agreement import MAIN_NIGHTS
from .ring.intervals import first_cutover_local, intervals
from .scores import constants as c
from .scores.night import lookback
from .scores.readiness import deviation, low_to_wake

SCORED = ("sleep", "readiness")
COMPONENTS = (*SCORED, "activity")  # activity: measurements only, its score waits for its gate (3.8, D2)
CONFIG_KEY = "own_scores_shown"
# The nights a day's score reads before it: body temperature's 60-day spread of deviations, each against the
# 28 nights before it; HRV's long baseline; timing's regularity.
LOOKBACK_DAYS = max(c.BASELINE_DAYS + c.TEMP_DEVIATION_DAYS, c.HRV_LONG_FIRST, c.REGULARITY_DAYS)
_NIGHTS = f"SELECT * FROM ({MAIN_NIGHTS}) WHERE day BETWEEN ? AND ?"

LABELS = {
    "total_sleep": "Total sleep", "efficiency": "Efficiency", "latency": "Latency", "restfulness": "Restfulness",
    "timing": "Timing", "resting_heart_rate": "Resting heart rate", "hrv_balance": "HRV balance",
    "body_temperature": "Body temperature", "early_hrv": "Early-night HRV", "recovery_index": "Recovery index",
    "sleep_balance": "Sleep balance", "previous_night": "Previous night",
}
REQUIRED = {"sleep": ("total_sleep",), "readiness": c.READINESS_REQUIRED}
NO_NIGHT = "No night recorded"


def shown() -> set:
    """The components the owner chose to show (config key own_scores_shown); none by default."""
    from .config import config_manager  # late: importing it creates the config file

    value = config_manager.get_config().get(CONFIG_KEY)
    return {k for k in value if k in COMPONENTS} if isinstance(value, list) else set()


def nights(conn: Connection, start: date, end: date) -> dict:
    """
    {day: features} of the main long nights in [start - LOOKBACK_DAYS, end], both eras (ring- ids are ring), but
    none older than LOOKBACK_DAYS before the first ring cutover; {} without a ring or before its first night.
    """
    cutover = first_cutover_local(conn)
    if cutover is None or end <= cutover.date():  # only days after a cutover score
        return {}
    lo = max(start, cutover.date()) - timedelta(days=LOOKBACK_DAYS)
    raw = conn.connection.driver_connection
    cursor = raw.cursor()
    cursor.row_factory = sqlite3.Row
    rows = cursor.execute(_NIGHTS, (lo.isoformat(), end.isoformat()))
    out = {}
    for row in rows.fetchall():
        session = dict(row)
        night = scores.features(raw, session, "ring" if str(session["id"]).startswith("ring-") else "oura")
        out[night["day"]] = night
    return out


def _ring_days(found: dict, start: date, end: date) -> list:
    return [d for d, n in sorted(found.items()) if start <= d <= end and n["era"] == "ring"]


def load(conn: Connection, columns: Iterable[str], start: date, end: date) -> Dict[str, pd.Series]:
    """The own scores of the ring days in [start, end], each a Series indexed by date (missing days absent)."""
    kinds = [k for k in SCORED if f"{k}_score" in set(columns)]
    if not kinds:
        return {}
    found = nights(conn, start, end)
    days = _ring_days(found, start, end)
    out = {}
    for kind in kinds:
        values = {d: scores.score(kind, d, found)[0] for d in days}
        out[f"{kind}_score"] = pd.Series({d: v for d, v in values.items() if v is not None}, dtype=float)
    return out


def _in_interval(conn: Connection, day: date) -> bool:
    """`day` is a ring-era day: after a ring's cutover date, up to its end date (ring.intervals.era_index's rule)."""
    return any(i.start_local is not None and i.start_local.date() < day
               and (i.end_local is None or day <= i.end_local.date()) for i in intervals(conn))


def _round(value: Optional[float], decimals: int = 0):
    if value is None:
        return None
    return round(value) if decimals == 0 else round(value, decimals)


def _inputs(kind: str, day: date, found: dict) -> dict:
    """{contributor: (the night's input, unit)} where the input is one value of D's night."""
    n = found[day]
    if kind == "sleep":
        mid = n.get("midpoint")
        return {"total_sleep": (_round(n.get("tst_s")), "s"), "efficiency": (_round(n.get("efficiency"), 1), "%"),
                "latency": (_round(n.get("latency_s")), "s"), "restfulness": (_round(n.get("waso_s")), "s"),
                "timing": (mid.strftime("%H:%M") if mid else None, "clock")}
    ln, early, recovery = n.get("ln_rmssd"), n.get("early_ln_rmssd"), low_to_wake(n)
    return {"resting_heart_rate": (_round(n.get("lowest_hr")), "bpm"),
            "hrv_balance": (_round(math.exp(ln)) if ln is not None else None, "ms"),
            "body_temperature": (_round(deviation(day, found), 2), "°C"),
            "early_hrv": (_round(math.exp(early)) if early is not None else None, "ms"),
            "recovery_index": (_round(recovery.total_seconds()) if recovery is not None else None, "s"),
            "sleep_balance": (None, None), "previous_night": (None, None)}


def component(kind: str, day: date, found: dict) -> dict:
    """One entry of the block (design 6.2, 6.6): score, calibrating, reason and contributors."""
    entry = {"id": f"own.{kind}_score", "score": None, "calibrating": False, "reason": None, "contributors": []}
    night = found.get(day)
    if night is None or night["era"] != "ring":
        return {**entry, "reason": NO_NIGHT}
    if kind == "readiness":
        # Resting HR needs 7 earlier ring nights; below 14 the baselines are still settling.
        n = len(lookback(found, day, c.BASELINE_DAYS, 1, "lowest_hr", "ring"))
        entry["calibrating"] = n < c.BASELINE_SETTLED_VALUES
        if n < c.BASELINE_MIN_VALUES:
            return {**entry, "reason": f"Calibrating: {n} of {c.BASELINE_MIN_VALUES} nights"}
    score, values = scores.score(kind, day, found)
    inputs = _inputs(kind, day, found)
    weights = c.READINESS_WEIGHTS if kind == "readiness" else c.SLEEP_WEIGHTS
    entry["contributors"] = [{"key": k, "label": LABELS[k] + (" (not counted)" if weights[k] == 0 else ""),
                              "score": v, "input": inputs[k][0], "unit": inputs[k][1]} for k, v in values.items()]
    if score is None:
        missing = [LABELS[k].lower() for k in REQUIRED[kind] if values.get(k) is None]
        entry["reason"] = "Not enough data: " + (", ".join(missing) if missing else "too few contributors")
    entry["score"] = score
    return entry


ACTIVITY_MEASURES = ("worn_min", "active_min", "motion_known_min", "eligible_hours", "moved_hours", "sedentary_hours")


def activity(conn: Connection, day: date) -> dict:
    """The day's own activity measurements (3.8) from the ring's bins, waking minutes only; not a score. Measures
    are null on a day without bins; valid = at least 600 worn waking minutes."""
    found = scores.activity_days(conn.connection.driver_connection, "ring", day, day).get(day)
    return {"id": "own.activity", "version": scores.activity_version(), "valid": bool(found and found["valid"]),
            "measurements": {k: found[k] if found else None for k in ACTIVITY_MEASURES}}


def block(conn: Connection, day: date) -> Optional[dict]:
    """get_day's own_scores: null outside ring intervals; a hidden component is null."""
    if not _in_interval(conn, day):
        return None
    show = shown()
    found = nights(conn, day, day) if show & set(SCORED) else {}
    out = {"version": scores.version(),
           **{kind: component(kind, day, found) if kind in show else None for kind in SCORED}, "activity": None}
    # "activity" stays null: the app reads it as a score (app_view._own). The measurements
    # get their own key, present only when shown, so the block's default shape is unchanged.
    if "activity" in show:
        out["activity_measures"] = activity(conn, day)
    return out
