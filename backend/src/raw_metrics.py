"""
Nightly metrics computed by Cracked Oura from the ring's raw readings (the `temperature` and
`heart_rate` tables), not taken from Oura's own calculations. They keep the insights working if
an export ever lacks Oura's derived numbers (e.g. after a membership ends), and they're
available as ordinary catalogue metrics everywhere else.

All three use the main sleep of each day (the same night as the "night.*" metrics: the longest
long_sleep session ending that day) and the readings recorded between its bedtime start and end.
Timestamps in both tables are stored as local wall-clock time, so they compare directly.
"""
from __future__ import annotations

from datetime import date, timedelta
from typing import Dict, Iterable, Sequence

import pandas as pd
from sqlalchemy import text
from sqlalchemy.engine import Connection

from .metric_catalog import MAIN_NIGHT_ORDER
from .ring.intervals import era_boundaries, era_index

# A night needs at least this many readings (temperature: about one a minute) ...
MIN_TEMP_READINGS = 30
# Readings below this are the ring off or loose, not skin.
MIN_SKIN_TEMP = 30.0
# The night's temperature is its warm plateau: this quantile of the readings. Checked against
# Oura's own deviation on real data: it tracks it far better than the median or mean (the
# start of the night, while the skin warms up, drags those down by a varying amount).
SKIN_TEMP_QUANTILE = 0.95
# ... and this many 5-minute heart-rate averages to get a value.
MIN_HR_BINS = 6
HR_BIN = "5min"
# Skin temperature vs usual: tonight minus the median of the previous 28 nights (7+ needed).
TEMP_BASELINE_DAYS = 28
TEMP_BASELINE_MIN = 7

COLUMNS = ("skin_temp", "skin_temp_deviation", "lowest_hr_raw")

_MAIN_NIGHTS = f"""
    SELECT day, bedtime_start, bedtime_end FROM (
        SELECT ss.*, ROW_NUMBER() OVER (
            PARTITION BY day
            ORDER BY {MAIN_NIGHT_ORDER}
        ) AS rn
        FROM sleep_session ss WHERE day BETWEEN :start AND :end
    ) WHERE rn = 1 AND bedtime_start IS NOT NULL AND bedtime_end IS NOT NULL
"""

_EMPTY = pd.DataFrame(columns=["day", "ts", "v"])


def _to_datetime(values: pd.Series) -> pd.Series:
    return pd.to_datetime(values.astype(str).str[:19], format="%Y-%m-%d %H:%M:%S", errors="coerce")


def _readings(conn: Connection, table: str, column: str, start: date, end: date) -> pd.DataFrame:
    """(day, timestamp, value) of the raw readings inside each main night in [start, end]."""
    params = {"start": start.isoformat(), "end": end.isoformat()}
    nights = pd.DataFrame(conn.execute(text(_MAIN_NIGHTS), params).fetchall(), columns=["day", "s", "e"])
    if nights.empty:
        return _EMPTY
    nights["day"] = pd.to_datetime(nights["day"].astype(str).str[:10], errors="coerce").dt.date
    nights["s"], nights["e"] = _to_datetime(nights["s"]), _to_datetime(nights["e"])
    nights = nights.dropna().sort_values("s").reset_index(drop=True)
    if nights.empty:
        return _EMPTY

    # One indexed range read of the whole period, then each reading is matched to the night it
    # falls in (main nights don't overlap): far faster than a range join in SQLite.
    rows = conn.execute(
        text(f"SELECT timestamp, {column} FROM {table} WHERE timestamp >= :lo AND timestamp <= :hi"),
        {"lo": nights["s"].min().strftime("%Y-%m-%d %H:%M:%S"),
         "hi": nights["e"].max().strftime("%Y-%m-%d %H:%M:%S.999999")},
    ).fetchall()
    readings = pd.DataFrame(rows, columns=["ts", "v"])
    if readings.empty:
        return _EMPTY
    readings["ts"] = _to_datetime(readings["ts"])
    readings["v"] = pd.to_numeric(readings["v"], errors="coerce")
    readings = readings.dropna()
    idx = nights["s"].searchsorted(readings["ts"], side="right") - 1
    valid = idx >= 0
    idx_clipped = idx.clip(min=0)
    inside = valid & (readings["ts"].to_numpy() <= nights["e"].to_numpy()[idx_clipped])
    out = readings[inside].copy()
    out["day"] = nights["day"].to_numpy()[idx_clipped[inside]]
    return out[["day", "ts", "v"]]


def _skin_temp(conn: Connection, start: date, end: date) -> pd.Series:
    """Skin temperature (°C) of each main night: the warm plateau (SKIN_TEMP_QUANTILE of its readings)."""
    frame = _readings(conn, "temperature", "skin_temp", start, end)
    frame = frame[frame["v"] >= MIN_SKIN_TEMP]
    if frame.empty:
        return pd.Series(dtype=float)
    grouped = frame.groupby("day")["v"]
    plateau = grouped.quantile(SKIN_TEMP_QUANTILE)
    return plateau[grouped.size() >= MIN_TEMP_READINGS]


def _lowest_hr(conn: Connection, start: date, end: date) -> pd.Series:
    """Lowest 5-minute average heart rate (bpm) during each main night."""
    frame = _readings(conn, "heart_rate", "bpm", start, end)
    if frame.empty:
        return pd.Series(dtype=float)
    frame = frame.assign(bin=frame["ts"].dt.floor(HR_BIN))
    bins = frame.groupby(["day", "bin"])["v"].mean()
    per_night = bins.groupby(level="day")
    lowest = per_night.min()
    return lowest[per_night.size() >= MIN_HR_BINS]


def _deviation(nightly: pd.Series, start: date, end: date, boundaries: Sequence[date] = ()) -> pd.Series:
    """
    Each night minus the median of the previous TEMP_BASELINE_DAYS calendar days' nights.
    `boundaries` are the era boundary dates (ring cutovers and ends): a night's baseline uses only nights
    of its own era, because the two sources measure differently. So the first TEMP_BASELINE_MIN nights
    after a boundary have no deviation.
    """
    if nightly.empty:
        return pd.Series(dtype=float)
    first = min(nightly.index)
    days = pd.Index([first + timedelta(days=i) for i in range((end - first).days + 1)])
    series = nightly.reindex(days).astype(float)
    eras = [era_index(boundaries, d) for d in days]
    baseline = series.groupby(eras, sort=False).transform(
        lambda s: s.shift(1).rolling(TEMP_BASELINE_DAYS, min_periods=TEMP_BASELINE_MIN).median())
    deviation = (series - baseline).dropna()
    return deviation[[d >= start for d in deviation.index]]


def load(conn: Connection, columns: Iterable[str], start: date, end: date) -> Dict[str, pd.Series]:
    """The requested raw-derived columns for [start, end], each a Series indexed by date (missing days absent)."""
    wanted = set(columns)
    out: Dict[str, pd.Series] = {}
    if wanted & {"skin_temp", "skin_temp_deviation"}:
        # The deviation needs the nights before `start` for its baseline.
        temps = _skin_temp(conn, start - timedelta(days=TEMP_BASELINE_DAYS), end)
        if "skin_temp" in wanted:
            out["skin_temp"] = temps[[d >= start for d in temps.index]] if not temps.empty else temps
        if "skin_temp_deviation" in wanted:
            out["skin_temp_deviation"] = _deviation(temps, start, end, era_boundaries(conn))
    if "lowest_hr_raw" in wanted:
        out["lowest_hr_raw"] = _lowest_hr(conn, start, end)
    return out
