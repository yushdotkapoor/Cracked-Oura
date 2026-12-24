"""
The catalogue of daily metrics and one loader for them. Shared by the data API, the insights
engine and the phone's screens, so every part of the app names and scales metrics the same way.

Metric ids are stable strings like "sleep.score", "readiness.hrv_balance", "night.average_hrv".
Values come back in display units (hours, minutes, ms, bpm, °C, ...), already scaled.

    from backend.src.metric_catalog import CATALOG, load_daily, load_tag_events
    df = load_daily(["sleep.score", "night.average_hrv"], start=date(2026, 1, 1), end=date(2026, 3, 1))
    # -> DataFrame indexed by datetime.date (every day in range, NaN where missing), one column per id

Day convention (Oura's): sleep, readiness and "night.*" metrics belong to the day you wake up;
activity metrics to the calendar day. A tag logged on the evening of day D therefore shows up
in the sleep/readiness metrics of day D+1 (see load_tag_events: `night_day`).
"""
from __future__ import annotations

import json
from dataclasses import asdict, dataclass
from types import MappingProxyType
from datetime import date, datetime, timedelta
from typing import Callable, Dict, Iterable, List, Mapping, Optional

import pandas as pd
from sqlalchemy import text
from sqlalchemy.engine import Engine


@dataclass(frozen=True)
class Metric:
    id: str
    label: str
    unit: str  # display unit; "" for unitless scores
    category: str  # sleep | readiness | activity | night | stress | body | own
    table: str
    column: str  # SQL column; for JSON contributors this is the JSON column
    json_key: Optional[str] = None  # key inside a JSON column
    scale: float = 1.0  # stored value * scale = display value
    higher_is_better: Optional[bool] = True  # None = neither (e.g. bedtime, temperature)
    decimals: int = 0
    description: str = ""
    kind: str = "number"  # number | score | duration | time_of_day | ordinal
    # An own score or estimate (own_scores.py, energy.py), or Apple Health's steps: looked up by id only, never in a
    # catalogue-wide loop (those use SHARED).
    own: bool = False

    def to_dict(self) -> dict:
        return asdict(self)


def _scores(category: str, table: str, keys: Dict[str, str]) -> List[Metric]:
    return [
        Metric(f"{category}.{key}", label, "", category, table, "contributors", json_key=key, kind="score",
               description=f"{category.title()} contributor (0-100)")
        for key, label in keys.items()
    ]


# Metrics on this pseudo-table are computed from raw readings by raw_metrics.load, not read from a column.
RAW_TABLE = "raw"
# ... and these by own_scores.load: our own scores, computed on read from ring nights and never stored.
OWN_TABLE = "own"
# ... and these by energy.load: our own calories, computed on read from the ring's MET minutes and the owner's profile.
ENERGY_TABLE = "energy"
# The steps the phone sent from Apple Health: a series of its own, never mixed into Oura's activity.steps.
HEALTH_STEPS = "health.steps"

_METRICS: List[Metric] = [
    # --- Scores ---
    Metric("sleep.score", "Sleep score", "", "sleep", "sleep", "score", kind="score"),
    Metric("readiness.score", "Readiness score", "", "readiness", "readiness", "score", kind="score"),
    Metric("activity.score", "Activity score", "", "activity", "activity", "score", kind="score"),
    *_scores("sleep", "sleep", {
        "deep_sleep": "Deep sleep (contributor)", "efficiency": "Efficiency (contributor)",
        "latency": "Latency (contributor)", "rem_sleep": "REM sleep (contributor)",
        "restfulness": "Restfulness", "timing": "Timing", "total_sleep": "Total sleep (contributor)",
    }),
    *_scores("readiness", "readiness", {
        "activity_balance": "Activity balance", "body_temperature": "Body temperature (contributor)",
        "hrv_balance": "HRV balance", "previous_day_activity": "Previous day activity",
        "previous_night": "Previous night", "recovery_index": "Recovery index",
        "resting_heart_rate": "Resting heart rate (contributor)", "sleep_balance": "Sleep balance",
    }),
    *_scores("activity", "activity", {
        "meet_daily_targets": "Meet daily targets", "move_every_hour": "Move every hour",
        "recovery_time": "Recovery time", "stay_active": "Stay active",
        "training_frequency": "Training frequency", "training_volume": "Training volume",
    }),
    # --- The main night (longest long_sleep session that ends on that day) ---
    Metric("night.total_sleep", "Total sleep", "h", "night", "sleep_session", "total_sleep_duration",
           scale=1 / 3600, decimals=2, kind="duration"),
    Metric("night.deep_sleep", "Deep sleep", "h", "night", "sleep_session", "deep_sleep_duration",
           scale=1 / 3600, decimals=2, kind="duration"),
    Metric("night.rem_sleep", "REM sleep", "h", "night", "sleep_session", "rem_sleep_duration",
           scale=1 / 3600, decimals=2, kind="duration"),
    Metric("night.light_sleep", "Light sleep", "h", "night", "sleep_session", "light_sleep_duration",
           scale=1 / 3600, decimals=2, higher_is_better=None, kind="duration"),
    Metric("night.awake_time", "Awake time", "min", "night", "sleep_session", "awake_time",
           scale=1 / 60, higher_is_better=False, kind="duration"),
    Metric("night.time_in_bed", "Time in bed", "h", "night", "sleep_session", "time_in_bed",
           scale=1 / 3600, decimals=2, higher_is_better=None, kind="duration"),
    Metric("night.latency", "Time to fall asleep", "min", "night", "sleep_session", "latency",
           scale=1 / 60, higher_is_better=False, kind="duration"),
    Metric("night.efficiency", "Sleep efficiency", "%", "night", "sleep_session", "efficiency"),
    Metric("night.average_hrv", "HRV (night average)", "ms", "night", "sleep_session", "average_hrv"),
    Metric("night.average_heart_rate", "Heart rate (night average)", "bpm", "night", "sleep_session",
           "average_heart_rate", higher_is_better=False, decimals=1),
    Metric("night.lowest_heart_rate", "Resting heart rate (lowest)", "bpm", "night", "sleep_session",
           "lowest_heart_rate", higher_is_better=False),
    Metric("night.average_breath", "Respiratory rate", "/min", "night", "sleep_session", "average_breath",
           higher_is_better=None, decimals=1),
    Metric("night.restless_periods", "Restless periods", "", "night", "sleep_session", "restless_periods",
           higher_is_better=False),
    Metric("night.bedtime", "Bedtime", "h", "night", "sleep_session", "start_time", higher_is_better=None,
           decimals=2, kind="time_of_day",
           description="Hours after 18:00 local time (e.g. 5.0 = 23:00, 6.5 = 00:30)"),
    Metric("night.wake_time", "Wake time", "h", "night", "sleep_session", "end_time", higher_is_better=None,
           decimals=2, kind="time_of_day", description="Hours after midnight local time"),
    # --- Body ---
    Metric("readiness.temperature_deviation", "Temperature deviation", "°C", "body", "readiness",
           "temperature_deviation", higher_is_better=None, decimals=2),
    Metric("sleep.average_spo2", "Blood oxygen (SpO2)", "%", "body", "sleep", "average_spo2", decimals=1),
    Metric("sleep.breathing_disturbance_index", "Breathing disturbance index", "", "body", "sleep",
           "breathing_disturbance_index", higher_is_better=False),
    Metric("body.vascular_age", "Cardiovascular age", "years", "body", "cardiovascular_age", "vascular_age",
           higher_is_better=False),
    # --- Computed by Cracked Oura from the ring's raw readings (see raw_metrics.py) ---
    Metric("body.skin_temp", "Skin temperature (night)", "°C", "body", RAW_TABLE, "skin_temp",
           higher_is_better=None, decimals=2,
           description="Skin temperature during the main sleep (its warm plateau: the 95th percentile of the "
                       "ring's raw readings)"),
    Metric("body.skin_temp_deviation", "Skin temperature vs usual", "°C", "body", RAW_TABLE,
           "skin_temp_deviation", higher_is_better=None, decimals=2,
           description="Last night's skin temperature minus the median of the previous 28 nights, computed by "
                       "Cracked Oura from raw readings"),
    Metric("night.lowest_hr_raw", "Lowest heart rate (raw readings)", "bpm", "night", RAW_TABLE, "lowest_hr_raw",
           higher_is_better=False,
           description="Lowest 5-minute average heart rate during the main sleep, computed by Cracked Oura from "
                       "the ring's raw heart-rate readings"),
    # --- Activity ---
    Metric("activity.steps", "Steps", "", "activity", "activity", "steps"),
    Metric("activity.active_calories", "Active calories", "kcal", "activity", "activity", "active_calories"),
    Metric("activity.total_calories", "Total calories", "kcal", "activity", "activity", "total_calories",
           higher_is_better=None),
    Metric("activity.high_activity_time", "High activity", "min", "activity", "activity", "high_activity_time",
           scale=1 / 60, kind="duration"),
    Metric("activity.medium_activity_time", "Medium activity", "min", "activity", "activity",
           "medium_activity_time", scale=1 / 60, kind="duration"),
    Metric("activity.low_activity_time", "Low activity", "min", "activity", "activity", "low_activity_time",
           scale=1 / 60, kind="duration"),
    Metric("activity.sedentary_time", "Sedentary time", "h", "activity", "activity", "sedentary_time",
           scale=1 / 3600, decimals=1, higher_is_better=False, kind="duration"),
    # --- Stress & resilience ---
    Metric("stress.stress_high", "High stress time", "min", "stress", "readiness", "stress_high", scale=1 / 60,
           higher_is_better=False, kind="duration"),
    Metric("stress.recovery_high", "High recovery time", "min", "stress", "readiness", "recovery_high",
           scale=1 / 60, kind="duration"),
    Metric("stress.resilience_level", "Resilience level", "", "stress", "resilience", "level", kind="ordinal",
           description="1 limited, 2 adequate, 3 solid, 4 strong, 5 exceptional"),
    Metric("stress.sleep_recovery", "Sleep recovery (resilience)", "", "stress", "resilience", "sleep_recovery",
           kind="score"),
    Metric("stress.daytime_recovery", "Daytime recovery (resilience)", "", "stress", "resilience",
           "daytime_recovery", kind="score"),
    # --- Own scores (own_scores.py): only in get_day's own_scores block, the own baselines and the own history ---
    Metric("own.sleep_score", "Sleep score (own)", "", "own", OWN_TABLE, "sleep_score", kind="score", own=True,
           description="Computed by Cracked Oura from the ring's own data; not Oura's score and not on its scale"),
    Metric("own.readiness_score", "Readiness score (own)", "", "own", OWN_TABLE, "readiness_score", kind="score",
           own=True,
           description="Computed by Cracked Oura from the ring's own data; not Oura's score and not on its scale"),
    Metric("own.activity_score", "Activity score (own)", "", "own", OWN_TABLE, "activity_score", kind="score",
           own=True, description="Not computed yet"),
    # --- Own calories (energy.py): only while the owner shows them ---
    Metric("own.active_calories", "Active calories (own estimate)", "kcal", "own", ENERGY_TABLE, "active_calories",
           own=True, description="Estimated by Cracked Oura from the ring's activity records and your weight; not "
                                 "Oura's number"),
    Metric("own.total_calories", "Total calories (own estimate)", "kcal", "own", ENERGY_TABLE, "total_calories",
           higher_is_better=None, own=True,
           description="Estimated by Cracked Oura: resting energy from your profile (Mifflin-St Jeor) plus what the "
                       "ring's activity records add; not Oura's number"),
    # --- Apple Health (health.py): `own` keeps it out of every catalogue-wide loop, so no insight or score reads it ---
    Metric(HEALTH_STEPS, "Steps (Apple Health)", "", "activity", "health_steps", "steps", own=True,
           description="Counted by your iPhone, and your watch if you wear one; read from Apple Health"),
]

CATALOG: Dict[str, Metric] = {m.id: m for m in _METRICS}
# Every metric but those, in catalogue order: what every catalogue-wide loop iterates (pickers,
# get_day's metrics, the insights engine). tests/test_catalog_loops.py refuses any other.
SHARED: Mapping[str, Metric] = MappingProxyType({mid: m for mid, m in CATALOG.items() if not m.own})

RESILIENCE_LEVELS = {"limited": 1, "adequate": 2, "solid": 3, "strong": 4, "exceptional": 5}

# Oura's enhanced tag codes -> friendly labels. Unknown codes are shown as their cleaned-up code.
TAG_LABELS = {
    "tag_generic_alcohol": "Alcohol",
    "tag_generic_late_meal": "Late meal",
    "tag_generic_caffeine": "Caffeine",
    "tag_generic_sauna": "Sauna",
    "tag_generic_nocturnal_awakening": "Woke up at night",
    "tag_generic_stress": "Stress",
    "tag_generic_sick": "Sick",
    "tag_generic_travel": "Travel",
}


def tag_label(code: Optional[str], custom_name: Optional[str] = None) -> str:
    if custom_name:
        return custom_name
    if not code:
        return "Tag"
    if code in TAG_LABELS:
        return TAG_LABELS[code]
    return code.replace("tag_generic_", "").replace("tag_", "").replace("_", " ").capitalize()


def get_metric(metric_id: str) -> Metric:
    try:
        return CATALOG[metric_id]
    except KeyError:
        raise KeyError(f"Unknown metric '{metric_id}'") from None


def _engine() -> Engine:
    from backend.src.database import engine  # late import: the data dir is resolved at import time

    return engine


def _parse_dt(value) -> Optional[datetime]:
    if value is None:
        return None
    if isinstance(value, datetime):
        return value
    try:
        return datetime.fromisoformat(str(value))
    except ValueError:
        return None


def _hours_after(value, origin_hour: int) -> Optional[float]:
    dt = _parse_dt(value)
    if dt is None:
        return None
    hours = dt.hour + dt.minute / 60 + dt.second / 3600 - origin_hour
    return hours + 24 if hours < 0 else hours


_TRANSFORMS: Dict[str, Callable] = {
    "night.bedtime": lambda v: _hours_after(v, 18),
    "night.wake_time": lambda v: _hours_after(v, 0),
    "stress.resilience_level": lambda v: RESILIENCE_LEVELS.get(str(v).lower()) if v is not None else None,
}


# The main night of a day: a long_sleep first, then the most sleep. A ring session's amount is its time in
# bed (its sleep estimate may be missing); any other session's is Oura's total sleep, exactly as before.
# The prefix test is exact and case-sensitive (LIKE ignores ASCII case in SQLite).
MAIN_NIGHT_ORDER = (
    "CASE WHEN type = 'long_sleep' THEN 0 ELSE 1 END, "
    "CASE WHEN substr(id, 1, 5) = 'ring-' THEN COALESCE(time_in_bed, 0) "
    "ELSE COALESCE(total_sleep_duration, 0) END DESC"
)


def _main_nights_sql(columns: Iterable[str], start: date, end: date) -> tuple:
    cols = ", ".join(sorted(set(columns)))
    sql = f"""
        SELECT day, {cols} FROM (
            SELECT ss.*, ROW_NUMBER() OVER (
                PARTITION BY day
                ORDER BY {MAIN_NIGHT_ORDER}
            ) AS rn
            FROM sleep_session ss WHERE day BETWEEN :start AND :end
        ) WHERE rn = 1
    """
    return sql, {"start": start.isoformat(), "end": end.isoformat()}


def load_daily(metric_ids: Iterable[str], start: date, end: date, engine: Optional[Engine] = None) -> pd.DataFrame:
    """
    One row per day in [start, end] (inclusive, every day present, NaN where missing),
    one float column per metric id, values in display units.
    """
    ids = list(dict.fromkeys(metric_ids))
    metrics = [get_metric(i) for i in ids]
    index = pd.Index([start + timedelta(days=i) for i in range((end - start).days + 1)], name="day")
    out = pd.DataFrame(index=index, columns=ids, dtype=float)
    if not ids or end < start:
        return out
    engine = engine or _engine()

    by_table: Dict[str, List[Metric]] = {}
    for m in metrics:
        by_table.setdefault(m.table, []).append(m)

    columns_out: Dict[str, pd.Series] = {}
    with engine.connect() as conn:
        for table, ms in by_table.items():
            columns = {m.column for m in ms}
            if table in (RAW_TABLE, OWN_TABLE, ENERGY_TABLE):
                from backend.src import energy, own_scores, raw_metrics

                source = {RAW_TABLE: raw_metrics, OWN_TABLE: own_scores, ENERGY_TABLE: energy}[table]
                computed = source.load(conn, columns, start, end)
                for m in ms:
                    values = computed.get(m.column)
                    if values is not None and not values.empty:
                        columns_out[m.id] = (pd.to_numeric(values, errors="coerce") * m.scale).round(max(m.decimals, 4))
                continue
            if table == "sleep_session":
                sql, params = _main_nights_sql(columns, start, end)
            else:
                sql = f"SELECT day, {', '.join(sorted(columns))} FROM {table} WHERE day BETWEEN :start AND :end"
                params = {"start": start.isoformat(), "end": end.isoformat()}
            rows = conn.execute(text(sql), params).fetchall()
            if not rows:
                continue
            frame = pd.DataFrame(rows, columns=["day", *sorted(columns)] if table != "sleep_session"
                                 else ["day", *sorted(set(columns))])
            frame["day"] = pd.to_datetime(frame["day"].astype(str).str[:10], errors="coerce").dt.date
            frame = frame.dropna(subset=["day"]).drop_duplicates(subset="day", keep="last").set_index("day")

            parsed_json: Dict[str, pd.Series] = {}  # each JSON column is parsed once, not once per metric
            for m in ms:
                raw = frame[m.column]
                if m.json_key:
                    if m.column not in parsed_json:
                        parsed_json[m.column] = raw.map(_as_dict)
                    raw = parsed_json[m.column].map(lambda d, k=m.json_key: d.get(k) if d else None)
                if m.id in _TRANSFORMS:
                    values = pd.to_numeric(raw.map(_TRANSFORMS[m.id]), errors="coerce")
                else:
                    values = pd.to_numeric(raw, errors="coerce") * m.scale
                columns_out[m.id] = values.round(max(m.decimals, 4))

    for metric_id, values in columns_out.items():
        out[metric_id] = values.reindex(out.index).astype(float)
    return out


def _as_dict(value) -> Optional[dict]:
    if isinstance(value, dict):
        return value
    if isinstance(value, str):
        try:
            parsed = json.loads(value)
        except ValueError:
            return None
        return parsed if isinstance(parsed, dict) else None
    return None


def data_range(engine: Optional[Engine] = None) -> Optional[tuple]:
    """
    (first_day, last_day) with any daily data, or None for an empty database.
    Once a ring is registered, days with a sleep session and the last day with ring heart rate count
    too, so the last day always has something to show. With no ring the answer is unchanged.
    """
    from .ring.db import sql_datetime
    from .ring.intervals import first_cutover_local

    engine = engine or _engine()
    tables = "SELECT day AS d FROM sleep UNION ALL SELECT day FROM readiness UNION ALL SELECT day FROM activity"
    with engine.connect() as conn:
        cutover = first_cutover_local(conn)
        if cutover is not None:
            tables += " UNION ALL SELECT day FROM sleep_session"
        row = conn.execute(text(f"SELECT MIN(d), MAX(d) FROM ({tables})")).fetchone()
        first, last = (str(v)[:10] if v else None for v in (row[0], row[1])) if row else (None, None)
        if cutover is not None:
            stamp = conn.execute(text(
                "SELECT timestamp FROM heart_rate WHERE timestamp >= :c AND ring_id IS NOT NULL "
                "ORDER BY timestamp DESC LIMIT 1"
            ), {"c": sql_datetime(cutover)}).scalar()
            if stamp:
                ring_day = str(stamp)[:10]
                first = min(first, ring_day) if first else ring_day
                last = max(last, ring_day) if last else ring_day
    if not first:
        return None
    return date.fromisoformat(first), date.fromisoformat(last)


def load_tag_events(start: date, end: date, engine: Optional[Engine] = None) -> pd.DataFrame:
    """
    Tags whose local start date falls in [start, end].
    Columns: id, code, label, start_time, end_time, day (local date logged), night_day (the
    sleep/readiness day the tag can affect: day + 1, or the same day if logged before 06:00).
    """
    engine = engine or _engine()
    with engine.connect() as conn:
        rows = conn.execute(text(
            "SELECT id, tag_type_code, comment, start_time, end_time FROM tag "
            "WHERE date(start_time) BETWEEN :start AND :end ORDER BY start_time"
        ), {"start": start.isoformat(), "end": end.isoformat()}).mappings().all()
    records = []
    for r in rows:
        st = _parse_dt(r["start_time"])
        if st is None:
            continue
        records.append({
            "id": r["id"], "code": r["tag_type_code"], "label": tag_label(r["tag_type_code"]),
            "start_time": st, "end_time": _parse_dt(r["end_time"]),
            # Logged before 06:00 counts as the night already under way (e.g. 00:30 on a night out).
            "day": st.date(), "night_day": st.date() + timedelta(days=1 if st.hour >= 6 else 0),
        })
    return pd.DataFrame(records, columns=["id", "code", "label", "start_time", "end_time", "day", "night_day"])
