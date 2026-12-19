"""
The night adapter (3.4): one main-night sleep_session row of either shape, Oura-era (the importer's
[{timestamp, value}] series) or ring-era (derive's {interval, timestamp, items}), as one plain dict of features.
Times are local wall-clock, as stored. Only `skin_plateau` reads the database (the night's temperature readings).
"""

from __future__ import annotations

import json
import math
from datetime import date, datetime, timedelta
from typing import Any, Optional

from . import constants as c
from . import sleepwake

_SLOT = timedelta(seconds=c.SLOT_S)


def _json(raw: Any) -> Any:
    return json.loads(raw) if isinstance(raw, str) else raw


def to_datetime(raw: Any) -> Optional[datetime]:
    """A stored local time ('YYYY-MM-DD HH:MM:SS[.f]', ISO with or without an offset) as a naive wall-clock time."""
    if raw is None or isinstance(raw, datetime):
        return raw.replace(tzinfo=None) if raw else None
    return datetime.fromisoformat(str(raw)[:19].replace(" ", "T"))


def _number(raw: Any) -> Optional[float]:
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return None
    return value if math.isfinite(value) else None


def series(raw: Any) -> list:
    """(local time, value) pairs from a stored sequence, as data_api._sequence reads it."""
    data = _json(raw)
    if isinstance(data, dict) and isinstance(data.get("items"), list):
        start, step = to_datetime(data.get("timestamp")), _number(data.get("interval"))
        if start is None or not step:
            return []
        return [(start + timedelta(seconds=i * step), v) for i, v in enumerate(data["items"])]
    if not isinstance(data, list):
        return []
    return [(to_datetime(item["timestamp"]), item.get("value")) for item in data
            if isinstance(item, dict) and item.get("timestamp")]


def slot_state(value: Any) -> Optional[bool]:
    """The shared binary (3.2): False still (class / item 1), True moving (2-4), None unknown."""
    v = _number(value)
    if v not in (1, 2, 3, 4):
        return None
    return v != 1


def slots(raw: Any, start: datetime, count: int) -> list:
    """One binary value per 30-s slot from the window start; slot k covers [start + 30k s, start + 30(k+1) s)."""
    out: list = [None] * count
    for t, value in series(raw):
        k = (t - start) // _SLOT
        if 0 <= k < count:
            out[k] = slot_state(value)
    return out


def covered(raw: Any, era: str) -> list:
    """(start of the covered 5-min interval, value) of an HR or RMSSD series, nulls and zeros dropped. Oura-era
    values cover [ts, ts + 5 min) (the importer stamps each at its recording start); ring-era values cover
    [ts - 5 min, ts) (RING_HR_STAMP, [M 12])."""
    shift = c.HR_WINDOW if era == "ring" and c.RING_HR_STAMP == "end" else timedelta(0)
    out = []
    for t, value in series(raw):
        v = _number(value)
        if v:
            out.append((t - shift, v))
    return out


def window_at(windows: list, t: datetime) -> Optional[tuple]:
    """The (covered start, value) whose covered interval [start, start + 5 min) holds t, or None."""
    for start, value in windows:
        if start <= t < start + c.HR_WINDOW:
            return start, value
    return None


def lookback(nights: dict, day: date, first: int, last: int, key: str, era: Optional[str]) -> list:
    """The non-null `key` values of the nights in D-first ... D-last (days), of `era` only unless era is None."""
    out = []
    for back in range(last, first + 1):
        night = nights.get(day - timedelta(days=back))
        if night is not None and (era is None or night["era"] == era) and night.get(key) is not None:
            out.append(night[key])
    return out


def hypnogram_waso(phase_30s: Any, phase_5min: Any, start: datetime) -> dict:
    """WASO, awakenings and final wake from Oura's hypnogram (5.2): awake phases between the first and the last
    non-awake one; an awakening is >= 11 awake 30-s phases (or >= 2 awake 5-min phases) in a row."""
    for raw, step_s, run_min in ((phase_30s, c.SLOT_S, c.AWAKENING_30S_SLOTS),
                                 (phase_5min, 300, c.AWAKENING_5MIN_EPOCHS)):
        points = series(raw)
        codes = [_number(v) for _, v in points]
        asleep = [i for i, code in enumerate(codes) if code is not None and code != c.HYPNOGRAM_AWAKE]
        if not asleep:
            continue
        first, last = asleep[0], asleep[-1]
        waso = awakenings = run = 0
        for code in codes[first:last + 1] + [None]:
            if code == c.HYPNOGRAM_AWAKE:
                waso += 1
                run += 1
            else:
                awakenings += run >= run_min
                run = 0
        return {"waso_s": waso * step_s, "awakenings": awakenings,
                "final_wake": points[last][0] + timedelta(seconds=step_s)}
    return {"waso_s": None, "awakenings": None, "final_wake": None}


def early_ln_rmssd(hrv: list, start: datetime) -> Optional[float]:
    """Mean ln RMSSD of the 5-min windows starting in [start + 30 min, start + 210 min), >= 24 of 36 (3.7)."""
    lo, hi = start + c.EARLY_HRV_START, start + c.EARLY_HRV_END
    logs = [math.log(v) for t, v in hrv if lo <= t < hi]
    return sum(logs) / len(logs) if len(logs) >= c.EARLY_HRV_MIN_WINDOWS else None


def quantile(values: list, q: float) -> float:
    """Linear-interpolation quantile, as pandas' default (raw_metrics' plateau)."""
    xs = sorted(values)
    pos = q * (len(xs) - 1)
    lo = math.floor(pos)
    return xs[lo] + (xs[min(lo + 1, len(xs) - 1)] - xs[lo]) * (pos - lo)


def skin_plateau(readings: list) -> Optional[float]:
    """The night's warm plateau (raw_metrics._skin_temp): the 95 % quantile of readings >= 30.0 C, >= 30 of them."""
    warm = [v for v in readings if v is not None and v >= c.MIN_SKIN_TEMP]
    return quantile(warm, c.SKIN_TEMP_QUANTILE) if len(warm) >= c.MIN_TEMP_READINGS else None


def temperature_readings(conn, start: datetime, end: datetime, era: str) -> list:
    """The era's temperature readings in [start, end] (ring rows carry a ring_id, export rows none)."""
    owner = "ring_id IS NOT NULL" if era == "ring" else "ring_id IS NULL"
    rows = conn.execute(f"SELECT skin_temp FROM temperature WHERE timestamp >= ? AND timestamp <= ? AND {owner}",
                        (start.strftime("%Y-%m-%d %H:%M:%S"), end.strftime("%Y-%m-%d %H:%M:%S.999999")))
    return [_number(v) for (v,) in rows]


def midpoint(onset: Optional[datetime], final_wake: Optional[datetime]) -> Optional[datetime]:
    return onset + (final_wake - onset) / 2 if onset and final_wake else None


def features(conn, session: dict, era: str) -> dict:
    """The night's features; every value None when missing. conn (read-only) is used for the temperature only."""
    if era not in c.ERAS:
        raise ValueError
    start, end = to_datetime(session.get("bedtime_start")), to_datetime(session.get("bedtime_end"))
    tib = _number(session.get("time_in_bed"))
    if tib is None and start and end:
        tib = (end - start).total_seconds()
    count = math.ceil(tib / c.SLOT_S) if tib else 0
    hrv = covered(session.get("hrv_data"), era)
    average_hrv = _number(session.get("average_hrv"))
    night = {
        "era": era,
        "day": date.fromisoformat(str(session["day"])[:10]),
        "start": start,
        "time_in_bed_s": tib,
        "slots": slots(session.get("movement_30_sec"), start, count) if start else [],
        "hr": covered(session.get("hr_data"), era),
        "lowest_hr": _number(session.get("lowest_heart_rate")),
        "ln_rmssd": math.log(average_hrv) if (average_hrv or 0) > 0 else None,
        "early_ln_rmssd": early_ln_rmssd(hrv, start) if start else None,
        "skin_plateau": (skin_plateau(temperature_readings(conn, start, end, era))
                         if conn is not None and start and end else None),
        "temperature_deviation": None,
    }
    if (era != "oura" or _json(session.get("hr_data")) is not None) and len(night["hr"]) < c.HR_RULE_MIN_VALUES:
        # 6.6: below 6 HR values resting HR and HRV are missing. derive stores them from one value; in the Oura era
        # Oura's own values are dropped too when its HR series shows so few, an empty one included. An Oura night
        # with no series (absent, None, or the JSON 'null' the database stores for None) keeps Oura's values.
        night.update({"lowest_hr": None, "ln_rmssd": None, "early_ln_rmssd": None})
    if era == "oura":
        # V1 inputs (5.2): Oura's own durations, its hypnogram's WASO, onset = bedtime_start + latency.
        latency = _number(session.get("latency"))
        night.update({"tst_s": _number(session.get("total_sleep_duration")),
                      "efficiency": _number(session.get("efficiency")), "latency_s": latency,
                      "onset": start + timedelta(seconds=latency) if start and latency is not None else None})
        night.update(hypnogram_waso(session.get("sleep_phase_30_sec"), session.get("sleep_phase_5_min"), start)
                     if start else {"waso_s": None, "awakenings": None, "final_wake": None})
        night["temperature_deviation"] = _number((_json(session.get("readiness")) or {}).get("temperature_deviation"))
    else:
        # Ring era (3.4): the stored session's candidate, run on its slots. Before WP-OS5a stores a winner the rows
        # say ring-motion-1 or -2, and the default candidate stands in; after it, this equals the stored values.
        name = session.get("sleep_algorithm_version")
        run = sleepwake.candidate(name if name in c.CANDIDATES else c.DEFAULT_CANDIDATE, night)
        night.update({key: run[key] for key in ("tst_s", "efficiency", "latency_s", "waso_s", "awakenings",
                                                "onset", "final_wake")})
    night["midpoint"] = midpoint(night["onset"], night["final_wake"])
    return night
