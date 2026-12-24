"""
Our own calories and detected workouts of ring days (METRICS-2), computed on read from ring_met_5min (the ring's 0x50
records, one MET value a minute) and the owner's profile, never stored. They are estimates of ours, not Oura's numbers,
and no score reads them: this module is outside the scores package on purpose.

Formulas:
- Resting energy, kcal a day (Mifflin et al. 1990, Am J Clin Nutr 51:241-247, doi 10.1093/ajcn/51.2.241):
  10 x kg + 6.25 x cm - 5 x age, + 5 for a man or - 161 for a woman. It was fitted on ages 19 to 78.
- One MET is 1 kcal per kg and hour (Ainsworth et al. 2011, Compendium of Physical Activities,
  doi 10.1249/MSS.0b013e31821ece12). A minute at M MET costs (M - 1) x kg / 60 kcal above rest.
- Active calories: that cost summed over the minutes at 1.5 MET or more. The level is our choice: the upper edge of
  sedentary behaviour (Tremblay et al. 2017, doi 10.1186/s12966-017-0525-8), and what Oura's help page names.
- Total calories: a full day's resting energy plus that cost over every minute above 1 MET. A minute without a value
  counts as rest, so a total needs FULL_COVERED_MIN.
- A workout is a bout of 10 minutes or more at 3 MET or more (moderate intensity), interrupted by at most 2 minutes
  at a time (Troiano et al. 2008, doi 10.1249/mss.0b013e31815a51b3). Two rules are ours: BOUT_SHARE_PCT of its minutes
  have a value of 3 MET or more, and the mean of its values is 3 MET or more. Several bouts of one stretch are one
  workout, whose length, MET and heart rate are those of its bouts. No activity type is guessed.

A day (local midnight to midnight, after the first cutover's date) needs MIN_COVERED_MIN minutes with a value for its
active calories. Its total needs FULL_COVERED_MIN of them and the day to be over. Without a profile there are no
calories; workouts need none.

The owner shows each component with `cli energy show`, after devtools/energy_check.py said "pass" for it
(docs/dev/energy-check.md); until then everything here is hidden. The setting and the profile are read on every call.
"""
from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from typing import Dict, Iterable, List, Optional

import pandas as pd
from sqlalchemy import text
from sqlalchemy.engine import Connection

from . import paths
from .ring.db import sql_datetime
from .ring.intervals import first_cutover_local

CALORIES = ("active_calories", "total_calories")
COMPONENTS = (*CALORIES, "workouts")
COVERED = "covered_minutes"
CONFIG_KEY = "energy_shown"
PROFILE_KEY = "energy_profile"

MINUTE = timedelta(minutes=1)
DAY = timedelta(days=1)
ACTIVE_MET = 1.5
WORKOUT_MET = 3.0
WORKOUT_MIN = 10       # minutes
WORKOUT_GAP_MIN = 2    # minutes in a row below WORKOUT_MET, or without a value, that do not end a bout
MIN_COVERED_MIN = 600  # the 10 hours that make a valid day in Troiano et al. 2008, as the activity measures use
FULL_COVERED_MIN = 1320  # 22 hours, for a total: 2 hours a day off the finger to charge the ring and to wash
BOUT_SHARE_PCT = 80    # of a bout's minutes at WORKOUT_MET or more; and of its time with a heart rate, to show one
HR_BIN = timedelta(minutes=5)

SEX_CONSTANT = {"male": 5, "female": -161}
WEIGHT_KG, HEIGHT_CM, AGE = (30, 300), (120, 230), (18, 100)


@dataclass(frozen=True, repr=False)  # no repr: a profile must never reach a log
class Profile:
    weight_kg: float
    height_cm: float
    birth_year: int
    sex: str


def make_profile(value: object, today: date) -> Optional[Profile]:
    """The profile in a config value or CLI arguments ({weight_kg, height_cm, birth_year, sex}); None when it is
    missing, incomplete or out of range."""
    try:
        p = Profile(float(value["weight_kg"]), float(value["height_cm"]), int(value["birth_year"]), value["sex"])
    except (KeyError, TypeError, ValueError, OverflowError):
        return None
    ok = (WEIGHT_KG[0] <= p.weight_kg <= WEIGHT_KG[1] and HEIGHT_CM[0] <= p.height_cm <= HEIGHT_CM[1]
          and AGE[0] <= today.year - p.birth_year <= AGE[1] and p.sex in ("male", "female"))
    return p if ok else None


def _config() -> dict:
    """The settings, read from the file itself: loading config.py would create or rewrite it, also in a read-only tool.
    No lock, as ConfigManager.get_config: a write replaces the file in one step."""
    try:
        conf = json.loads((paths.get_user_data_dir() / "oura_config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return conf if isinstance(conf, dict) else {}


def profile() -> Optional[Profile]:
    return make_profile(_config().get(PROFILE_KEY), date.today())


def shown() -> set:
    """The components the owner chose to show (config key energy_shown); none by default."""
    value = _config().get(CONFIG_KEY)
    return {k for k in value if k in COMPONENTS} if isinstance(value, list) else set()


def shown_metrics() -> List[str]:
    """The catalogue ids of the shown calories, in COMPONENTS order."""
    found = shown()
    return [f"own.{k}" for k in CALORIES if k in found]


# --- The formulas, on plain values ---------------------------------------------------------------------------------

def resting_kcal(p: Profile, day: date) -> float:
    return 10 * p.weight_kg + 6.25 * p.height_cm - 5 * (day.year - p.birth_year) + SEX_CONSTANT[p.sex]


def active_kcal(mets: Iterable[float], p: Profile) -> float:
    return sum(m - 1 for m in mets if m >= ACTIVE_MET) * p.weight_kg / 60


def total_kcal(mets: Iterable[float], p: Profile, day: date) -> float:
    return resting_kcal(p, day) + sum(m - 1 for m in mets if m > 1) * p.weight_kg / 60


def workout_bouts(minutes: Dict[datetime, float]) -> List[List[tuple]]:
    """The workouts in {minute start: MET}, by start, each as its bouts [(start, end, MET values)]; end is exclusive.
    The bouts cut from one stretch (minutes at WORKOUT_MET with no longer gap than WORKOUT_GAP_MIN) are one workout."""
    runs: List[List[datetime]] = []
    for t in sorted(t for t, m in minutes.items() if m >= WORKOUT_MET):
        if runs and t - runs[-1][-1] <= (WORKOUT_GAP_MIN + 1) * MINUTE:
            runs[-1].append(t)
        else:
            runs.append([t])
    return [found for found in (_bouts_in(run, minutes) for run in runs) if found]


def _bouts_in(hits: List[datetime], minutes: Dict[datetime, float]) -> List[tuple]:
    """The bouts in a run of minutes at WORKOUT_MET or more: the part with the most of them that keeps every rule, then
    the same before and after it. So a sparse tail does not cost the solid workout before it."""
    for n in range(len(hits), WORKOUT_MIN * BOUT_SHARE_PCT // 100 - 1, -1):
        for i in range(len(hits) - n + 1):
            start, end = hits[i], hits[i + n - 1] + MINUTE
            length = (end - start) // MINUTE
            if length < WORKOUT_MIN or 100 * n < BOUT_SHARE_PCT * length:
                continue
            known = [minutes[t] for t in (start + k * MINUTE for k in range(length)) if t in minutes]
            if sum(known) / len(known) >= WORKOUT_MET:
                return [*_bouts_in(hits[:i], minutes), (start, end, known), *_bouts_in(hits[i + n:], minutes)]
    return []


# --- Reading the database ------------------------------------------------------------------------------------------

def _midnight(day: date) -> datetime:
    return datetime(day.year, day.month, day.day)


def ring_minutes(conn: Connection, start: datetime, end: datetime) -> Dict[datetime, float]:
    """{local minute start: MET} of the ring's bins starting in [start, end)."""
    rows = conn.execute(text(
        "SELECT timestamp, met0_x10, met1_x10, met2_x10, met3_x10, met4_x10 FROM ring_met_5min "
        "WHERE timestamp >= :a AND timestamp < :b"), {"a": sql_datetime(start), "b": sql_datetime(end)})
    out = {}
    for stamp, *values in rows:
        t = datetime.fromisoformat(stamp)
        out.update({t + i * MINUTE: v / 10 for i, v in enumerate(values) if v is not None})
    return out


def load(conn: Connection, columns: Iterable[str], start: date, end: date) -> Dict[str, pd.Series]:
    """The calories of the ring days in [start, end], and covered_minutes, each a Series indexed by date (missing days
    absent); {} without a profile."""
    p, cutover = profile(), first_cutover_local(conn)
    if p is None or cutover is None:
        return {}
    start = max(start, cutover.date() + DAY)
    if end < start:
        return {}
    days: Dict[date, List[float]] = {}
    for t, met in ring_minutes(conn, _midnight(start), _midnight(end) + DAY).items():
        days.setdefault(t.date(), []).append(met)
    newest = conn.execute(text("SELECT MAX(timestamp) FROM ring_met_5min")).scalar()
    out: Dict[str, dict] = {k: {} for k in (*CALORIES, COVERED)}
    for day, mets in days.items():
        if len(mets) < MIN_COVERED_MIN:
            continue
        out["active_calories"][day] = round(active_kcal(mets, p))
        out[COVERED][day] = len(mets)
        if len(mets) >= FULL_COVERED_MIN and newest >= sql_datetime(_midnight(day) + DAY):  # the day is over
            out["total_calories"][day] = round(total_kcal(mets, p, day))
    return {k: pd.Series(v, dtype=float) for k, v in out.items() if k in set(columns)}


def _heart_rate(conn: Connection, spans: List[tuple]) -> Optional[int]:
    """The mean of the ring's 5-minute heart rates over the spans [start, end), each weighted by its overlap; None when
    they cover less than BOUT_SHARE_PCT of them."""
    total = weight = length = 0.0
    for start, end in spans:
        length += (end - start).total_seconds()
        for stamp, bpm in conn.execute(text(
                "SELECT timestamp, bpm FROM heart_rate "
                "WHERE ring_id IS NOT NULL AND timestamp > :a AND timestamp < :b"),
                {"a": sql_datetime(start - HR_BIN), "b": sql_datetime(end)}):
            t = datetime.fromisoformat(stamp)
            overlap = (min(t + HR_BIN, end) - max(t, start)).total_seconds()
            total, weight = total + bpm * overlap, weight + overlap
    return round(total / weight) if 100 * weight >= BOUT_SHARE_PCT * length else None


def workouts(conn: Connection, day: date) -> List[dict]:
    """The workouts that start on `day` (read a day either side, so one across midnight is whole and counted once), from
    the first bout's start to the last one's end; minutes is the bouts' own, without the time between them."""
    lo, out = _midnight(day), []
    for found in workout_bouts(ring_minutes(conn, lo - DAY, lo + 2 * DAY)):
        spans, values = [(start, end) for start, end, _ in found], [m for *_, known in found for m in known]
        if spans[0][0].date() == day:
            out.append({"start_time": spans[0][0].isoformat(), "end_time": spans[-1][1].isoformat(),
                        "minutes": sum((end - start) // MINUTE for start, end in spans),
                        "average_met": round(sum(values) / len(values), 1),
                        "average_heart_rate": _heart_rate(conn, spans)})
    return out


def block(conn: Connection, day: date) -> Optional[dict]:
    """get_day's own_energy: null while everything is hidden, on a day up to the first cutover's date, and without a
    ring; a hidden component is null. covered_minutes: the minutes with a value, when active_calories has one."""
    show, cutover = shown(), first_cutover_local(conn)
    if not show or cutover is None or day <= cutover.date():
        return None
    found = load(conn, (*CALORIES, COVERED), day, day) if show & set(CALORIES) else {}
    out: dict = {k: int(found[k][day]) if k in show and k in found and day in found[k].index else None
                 for k in CALORIES}
    out[COVERED] = int(found[COVERED][day]) if out["active_calories"] is not None else None
    return {**out, "workouts": workouts(conn, day) if "workouts" in show else None}
