"""Readiness (3.7): resting HR, HRV balance, body temperature, recovery index, sleep balance, previous night;
early HRV for information only (weight 0)."""

from __future__ import annotations

from datetime import date, timedelta
from statistics import median
from typing import Optional

from . import constants as c
from . import sleep
from .curves import band, baseline, half_up, knots, mad
from .night import lookback


def _hrv_era(night: dict) -> Optional[str]:
    return night["era"] if c.HRV_ERA_SPLIT else None


def resting_heart_rate(day: date, nights: dict) -> Optional[float]:
    x = nights[day].get("lowest_hr")
    base = baseline(lookback(nights, day, c.BASELINE_DAYS, 1, "lowest_hr", nights[day]["era"]), c.RHR_FLOOR_BPM)
    return None if x is None or base is None else band((base.centre - x) / base.spread)


def hrv_balance(day: date, nights: dict) -> Optional[float]:
    """The 7-night mean ln RMSSD (>= 5 of D-6 ... D) against D-66 ... D-7 (>= 7)."""
    era = _hrv_era(nights[day])
    short = lookback(nights, day, c.HRV_SHORT_DAYS - 1, 0, "ln_rmssd", era)
    base = baseline(lookback(nights, day, c.HRV_LONG_FIRST, c.HRV_LONG_LAST, "ln_rmssd", era), c.HRV_FLOOR)
    if len(short) < c.HRV_SHORT_MIN or base is None:
        return None
    return band((sum(short) / len(short) - base.centre) / base.spread)


def deviation(day: date, nights: dict) -> Optional[float]:
    """Skin temperature vs usual: the plateau minus the median of the previous 28 days' plateaus of the era (>= 7),
    as raw_metrics' body.skin_temp_deviation; without one (no plateau tonight, or fewer than 7 earlier), Oura's own
    deviation (Oura era, 5.2; the ring era stores none)."""
    n = nights.get(day)
    if n is None:
        return None
    if n.get("skin_plateau") is not None:
        before = lookback(nights, day, c.TEMP_DEVIATION_DAYS, 1, "skin_plateau", n["era"])
        if len(before) >= c.TEMP_DEVIATION_MIN:
            return n["skin_plateau"] - median(before)
    return n.get("temperature_deviation")


def body_temperature(day: date, nights: dict) -> Optional[float]:
    """band(-dev / spread), spread = max(1.4826 x MAD of the deviations of D-60 ... D-1 (>= 7), 0.1 C)."""
    dev = deviation(day, nights)
    era = nights[day]["era"]
    devs = [deviation(day - timedelta(days=b), nights) for b in range(1, c.BASELINE_DAYS + 1)
            if nights.get(day - timedelta(days=b), {}).get("era") == era]
    devs = [d for d in devs if d is not None]
    if dev is None or len(devs) < c.BASELINE_MIN_VALUES:
        return None
    spread = max(c.MAD_SCALE * mad(devs, median(devs)), c.TEMP_FLOOR_C)
    return band(-dev / spread)


def early_hrv(day: date, nights: dict) -> Optional[float]:
    e = nights[day].get("early_ln_rmssd")
    base = baseline(lookback(nights, day, c.BASELINE_DAYS, 1, "early_ln_rmssd", _hrv_era(nights[day])), c.HRV_FLOOR)
    return None if e is None or base is None else band((e - base.centre) / base.spread)


def low_to_wake(night: dict) -> Optional[timedelta]:
    """Elapsed time from the start of the first 5-min HR window at the night's minimum HR to the final wake; None
    with fewer than 6 HR values or no final wake.
    shortcut: ring HR stamps are wall-clock, so on a ring night with a clock change this can be an hour off; upgrade
    when the stored series carry a UTC offset. Oura-era stamps are start + elapsed, so they are exact."""
    hr, wake = night.get("hr") or [], night.get("final_wake")
    if len(hr) < c.HR_RULE_MIN_VALUES or wake is None:
        return None
    return wake - min(hr, key=lambda window: window[1])[0]  # min keeps the first of equal values


def recovery_index(day: date, nights: dict) -> Optional[float]:
    x = low_to_wake(nights[day])
    return None if x is None else knots(x / timedelta(hours=1), c.RECOVERY_INDEX_KNOTS)


def sleep_balance(day: date, nights: dict) -> Optional[float]:
    """Debt = (14 / n) x sum(max(0, 7 h - TST)) over D-13 ... D, n >= 10 nights with a TST."""
    tst = lookback(nights, day, c.SLEEP_BALANCE_DAYS - 1, 0, "tst_s", nights[day]["era"])
    if len(tst) < c.SLEEP_BALANCE_MIN_NIGHTS:
        return None
    debt_s = c.SLEEP_BALANCE_DAYS / len(tst) * sum(max(0, c.SLEEP_NEED_S - t) for t in tst)
    return knots(debt_s / 3600, c.SLEEP_BALANCE_KNOTS)


def score(day: date, nights: dict) -> tuple:
    """(score 0-100 or None, {contributor: 0-100 or None}), rounded half up. Needs resting HR and HRV balance."""
    if day not in nights:
        return None, {}
    values = {"resting_heart_rate": resting_heart_rate(day, nights), "hrv_balance": hrv_balance(day, nights),
              "body_temperature": body_temperature(day, nights), "early_hrv": early_hrv(day, nights),
              "recovery_index": recovery_index(day, nights), "sleep_balance": sleep_balance(day, nights),
              "previous_night": sleep.score(day, nights)[0]}
    rounded = {k: None if v is None else half_up(v) for k, v in values.items()}
    if any(values[k] is None for k in c.READINESS_REQUIRED):
        return None, rounded
    return half_up(sleep.weighted(values, c.READINESS_WEIGHTS)), rounded
