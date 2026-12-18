"""Sleep own-1 (3.5): total sleep, efficiency, latency, restfulness and timing on one main night. No stages."""

from __future__ import annotations

from datetime import date, datetime
from statistics import median
from typing import Optional

from . import constants as c
from .curves import half_up, knots
from .night import lookback


def midpoint_m(t: datetime) -> float:
    """Minutes on the m scale: 18:00 = 0, 02:00 = 480, 04:00 = 600."""
    return (t.hour * 60 + t.minute + t.second / 60 - c.MIDPOINT_ORIGIN_MIN) % 1440


def restfulness(waso_s: Optional[float], awakenings: Optional[int]) -> Optional[float]:
    """The mean of the WASO and awakening curves; None unless both are known."""
    if waso_s is None or awakenings is None:
        return None
    return (knots(waso_s / 60, c.WASO_KNOTS) + knots(awakenings, c.AWAKENINGS_KNOTS)) / 2


def timing(day: date, nights: dict) -> Optional[float]:
    """The mean of the midpoint-window score and regularity (vs the median m of the previous 14 days' main nights
    of the era, >= 7); the window score alone without regularity."""
    midpoint = nights[day].get("midpoint")
    if midpoint is None:
        return None
    m = midpoint_m(midpoint)
    window = knots(m, c.MIDPOINT_KNOTS)
    usual = [midpoint_m(t) for t in lookback(nights, day, c.REGULARITY_DAYS, 1, "midpoint", nights[day]["era"])]
    if len(usual) < c.REGULARITY_MIN_NIGHTS:
        return window
    return (window + knots(abs(m - median(usual)), c.REGULARITY_KNOTS)) / 2


def contributors(day: date, nights: dict) -> dict:
    """Unrounded contributor values (0-100) of D's night, None when missing."""
    n = nights[day]
    return {
        "total_sleep": None if n.get("tst_s") is None else knots(n["tst_s"] / 3600, c.TOTAL_SLEEP_KNOTS),
        "efficiency": None if n.get("efficiency") is None else knots(n["efficiency"], c.EFFICIENCY_KNOTS),
        "latency": None if n.get("latency_s") is None else knots(n["latency_s"] / 60, c.LATENCY_KNOTS),
        "restfulness": restfulness(n.get("waso_s"), n.get("awakenings")),
        "timing": timing(day, nights),
    }


def weighted(values: dict, weights: dict) -> float:
    present = {k: v for k, v in values.items() if v is not None}
    return sum(weights[k] * v for k, v in present.items()) / sum(weights[k] for k in present)


def raw_score(day: date, nights: dict) -> tuple:
    """(unrounded score or None, unrounded contributors). Needs total_sleep and at least two others."""
    if day not in nights:
        return None, {}
    values = contributors(day, nights)
    others = sum(v is not None for k, v in values.items() if k != "total_sleep")
    if values["total_sleep"] is None or others < c.SLEEP_MIN_OTHERS:
        return None, values
    return weighted(values, c.SLEEP_WEIGHTS), values


def score(day: date, nights: dict) -> tuple:
    """(score 0-100 or None, {contributor: 0-100 or None}), rounded half up."""
    value, values = raw_score(day, nights)
    return (None if value is None else half_up(value),
            {k: None if v is None else half_up(v) for k, v in values.items()})
