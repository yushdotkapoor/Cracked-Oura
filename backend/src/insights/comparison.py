"""Compare two periods (this week vs last, before vs after, ...)."""
from __future__ import annotations

from datetime import timedelta

import numpy as np

from . import constants as C
from . import stats
from .data import DateLike, as_date, check_range, days, default_end, good_direction, meta, metric_ids, mval, \
    nanmean, nanmedian, num, pct_change, snapshot


def _periods(snap, a_start, a_end, b_start, b_end):
    """
    Period A defaults to the last 7 data days; period B to the same length right before A.
    diff and pct are A relative to B.
    """
    a_s, a_e = as_date(a_start, "a_start"), as_date(a_end, "a_end")
    b_s, b_e = as_date(b_start, "b_start"), as_date(b_end, "b_end")
    if a_e is None:
        a_e = a_s + timedelta(days=C.COMPARE_DEFAULT_DAYS - 1) if a_s is not None else default_end(snap)
    if a_s is None:
        a_s = a_e - timedelta(days=C.COMPARE_DEFAULT_DAYS - 1)
    check_range(a_s, a_e, ("a_start", "a_end"))
    length = (a_e - a_s).days + 1
    if b_e is None:
        b_e = b_s + timedelta(days=length - 1) if b_s is not None else a_s - timedelta(days=1)
    if b_s is None:
        b_s = b_e - timedelta(days=length - 1)
    check_range(b_s, b_e, ("b_start", "b_end"))
    return a_s, a_e, b_s, b_e


def compare(a_start: DateLike = None, a_end: DateLike = None, b_start: DateLike = None, b_end: DateLike = None,
            ids=None) -> dict:
    """Means, medians, difference (A - B), percent change and Hedges' g of each metric, plus both series."""
    snap = snapshot()
    ids = metric_ids(ids)
    a_s, a_e, b_s, b_e = _periods(snap, a_start, a_end, b_start, b_end)
    result = {
        "a": {"start": a_s.isoformat(), "end": a_e.isoformat(), "days": (a_e - a_s).days + 1},
        "b": {"start": b_s.isoformat(), "end": b_e.isoformat(), "days": (b_e - b_s).days + 1},
        "metrics": [],
        "series": {},
    }
    if snap.empty:
        return result
    snap.ensure(ids)
    a_days, b_days = days(a_s, a_e), days(b_s, b_e)
    for mid in ids:
        a = snap.series(mid, a_s, a_e)
        b = snap.series(mid, b_s, b_e)
        a_valid, b_valid = a[~np.isnan(a)], b[~np.isnan(b)]
        a_mean, b_mean = nanmean(a), nanmean(b)
        diff = a_mean - b_mean if a_mean is not None and b_mean is not None else None
        result["metrics"].append({
            **meta(mid),
            "a_mean": mval(mid, a_mean),
            "b_mean": mval(mid, b_mean),
            "a_median": mval(mid, nanmedian(a)),
            "b_median": mval(mid, nanmedian(b)),
            "diff": mval(mid, diff),
            "pct": pct_change(mid, a_mean, b_mean),
            "effect_size": num(stats.hedges_g(a_valid, b_valid), 2),
            "good": good_direction(mid, diff) if diff is not None else None,
            "a_n": int(a_valid.size),
            "b_n": int(b_valid.size),
        })
        result["series"][mid] = {
            "a": [{"offset": i, "t": d.isoformat(), "v": mval(mid, v)} for i, (d, v) in enumerate(zip(a_days, a))],
            "b": [{"offset": i, "t": d.isoformat(), "v": mval(mid, v)} for i, (d, v) in enumerate(zip(b_days, b))],
        }
    return result
