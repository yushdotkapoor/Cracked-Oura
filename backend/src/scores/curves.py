"""The curves (3.1): knots, band, half-up rounding and the median/MAD baselines. Pure functions."""

from __future__ import annotations

import math
from statistics import median
from typing import Iterable, NamedTuple, Optional, Sequence

from . import constants as c


def half_up(x: float) -> int:
    """Nearest integer, halves up (derive.half_up)."""
    return math.floor(x + 0.5)


def knots(x: float, points: Sequence[tuple]) -> float:
    """Piecewise-linear through (x, y) points sorted by x; flat outside them."""
    if x <= points[0][0]:
        return float(points[0][1])
    for (x0, y0), (x1, y1) in zip(points, points[1:]):
        if x <= x1:
            return y0 + (y1 - y0) * (x - x0) / (x1 - x0)
    return float(points[-1][1])


BAND_KNOTS = ((c.BAND_KNEE_D - c.BAND_KNEE_SCORE / c.BAND_SLOPE_PER_SD, 0), (c.BAND_KNEE_D, c.BAND_KNEE_SCORE),
              (c.BAND_TOP_D, 100))


def band(d: float) -> float:
    """d > 0 is better than usual: 100 from +0.5, 80 at -0.5, then 30 points per SD down to 0 at -19/6."""
    return knots(d, BAND_KNOTS)


class Baseline(NamedTuple):
    centre: float
    spread: float
    calibrating: bool   # fewer than BASELINE_SETTLED_VALUES values


def mad(values: Sequence[float], centre: float) -> float:
    return median(abs(v - centre) for v in values)


def baseline(values: Iterable[Optional[float]], floor: float) -> Optional[Baseline]:
    """Median and max(1.4826 x MAD, floor) of the non-null values; None below BASELINE_MIN_VALUES."""
    values = [v for v in values if v is not None]
    if len(values) < c.BASELINE_MIN_VALUES:
        return None
    centre = median(values)
    return Baseline(centre, max(c.MAD_SCALE * mad(values, centre), floor), len(values) < c.BASELINE_SETTLED_VALUES)
