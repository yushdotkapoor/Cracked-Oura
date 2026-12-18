"""Spearman correlations between daily metrics, same day or next day."""
from __future__ import annotations

from datetime import timedelta
from typing import Optional

import numpy as np

from backend.src.metric_catalog import CATALOG, SHARED

from . import constants as C
from . import stats
from .data import DateLike, as_lag, metric_id, mval, num, resolve_range, sig, snapshot


def _family(mid: str) -> Optional[str]:
    m = CATALOG[mid]
    if mid in C.RESILIENCE_FAMILY:
        return "resilience"
    if m.category in C.SCORE_FAMILIES and (mid == f"{m.category}.score" or m.json_key is not None):
        return m.category
    return None


def is_derived(a: str, b: str) -> bool:
    """True when one metric is computed from, or is part of, the other (a high rho says nothing new)."""
    fa = _family(a)
    return (fa is not None and fa == _family(b)) or frozenset((a, b)) in C.DERIVED_PAIRS


def _stats(idx: np.ndarray, x: np.ndarray, y: np.ndarray, length: int) -> dict:
    """
    rho, its interval and p-value. Consecutive days are not independent, so the interval and
    p-value use the effective sample size from the lag-1 autocorrelation of both rank series.
    """
    n = int(x.size)
    rho = stats.spearman(x, y) if n >= C.CORR_MIN_PAIRS else None
    if rho is None:
        return {"rho": None, "n": n, "n_eff": None, "ci_low": None, "ci_high": None, "p": None}
    r1 = []
    for v in (x, y):
        by_day = np.full(length, np.nan)
        by_day[idx] = stats.rankdata(v)
        r1.append(stats.lag1_autocorr(by_day))
    n_eff = stats.effective_n(n, *r1)
    lo, hi = stats.fisher_ci(rho, n_eff, C.SPEARMAN_SE_FACTOR)
    return {"rho": rho, "n": n, "n_eff": n_eff, "ci_low": lo, "ci_high": hi, "p": stats.correlation_p(rho, n_eff)}


def _pairs(snap, x_id: str, y_id: str, start, end, lag: int):
    """Aligned (days, x, y) with x on day d and y on day d + lag, both inside [start, end]."""
    x = snap.series(x_id, start, end)
    y = snap.series(y_id, start, end)
    if lag:
        y = np.r_[y[lag:], np.full(lag, np.nan)]
    mask = ~np.isnan(x) & ~np.isnan(y)
    return np.nonzero(mask)[0], x[mask], y[mask]


def correlations(target: str, start: DateLike = None, end: DateLike = None, lag=0) -> dict:
    """
    Every other metric's Spearman correlation with `target` over [start, end]. With lag=1 the
    other metric on day d is paired with the target on day d+1 ("does X today predict target
    tomorrow"). Pairs with fewer than 20 days or a constant side are left out. Independent pairs
    first, then derived ones (a score vs its own contributors, a total vs its parts), each by |rho|.
    Intervals, p-values and the `significant` flag (Benjamini-Hochberg) use the autocorrelation-
    corrected effective sample size `n_eff`.
    """
    target = metric_id(target, "target")
    lag = as_lag(lag)
    snap = snapshot()
    s, e = resolve_range(snap, start, end, C.DEFAULT_WINDOW_DAYS)
    result = {"target": target, "lag": lag, "n_days": 0, "results": []}
    if snap.empty:
        return result
    snap.ensure(SHARED)
    y_all = snap.series(target, s, e)
    if lag:
        y_all = np.r_[y_all[lag:], np.full(lag, np.nan)]
    result["n_days"] = int((~np.isnan(y_all)).sum())

    rows = []
    for mid in SHARED:
        if mid == target:
            continue
        idx, x, y = _pairs(snap, mid, target, s, e, lag)
        st = _stats(idx, x, y, y_all.size)
        if st["rho"] is None:
            continue
        rows.append({
            "id": mid, "label": CATALOG[mid].label,
            "rho": num(st["rho"], 3), "n": st["n"], "n_eff": num(st["n_eff"], 1),
            "ci_low": num(st["ci_low"], 3), "ci_high": num(st["ci_high"], 3),
            "p": sig(st["p"]), "strength": stats.strength(st["rho"]), "derived": is_derived(mid, target),
        })
    q = stats.benjamini_hochberg([r["p"] if r["p"] is not None else 1.0 for r in rows])
    for r, qi in zip(rows, q):
        r["significant"] = bool(qi < C.FDR_Q)
    rows.sort(key=lambda r: (r["derived"], -abs(r["rho"]), r["id"]))
    result["results"] = rows
    return result


def _bins(x: np.ndarray, y: np.ndarray) -> list:
    """Quintiles of x (merged where ties make edges equal) with the mean y in each."""
    if x.size < C.BIN_MIN_PAIRS:
        return []
    edges = np.unique(np.quantile(x, [0.0, 0.2, 0.4, 0.6, 0.8, 1.0]))
    if edges.size < 2:
        return []
    which = np.searchsorted(edges[1:-1], x, side="right")
    out = []
    for k in range(edges.size - 1):
        sel = which == k
        if sel.any():
            out.append({"x_low": float(edges[k]), "x_high": float(edges[k + 1]),
                        "y_mean": float(y[sel].mean()), "n": int(sel.sum())})
    return out


def correlation(x: str, y: str, start: DateLike = None, end: DateLike = None, lag=0) -> dict:
    """One pair in detail: rho with its interval, a least-squares line, the points and quintile bins."""
    x = metric_id(x, "x")
    y = metric_id(y, "y")
    lag = as_lag(lag)
    snap = snapshot()
    s, e = resolve_range(snap, start, end, C.DEFAULT_WINDOW_DAYS)
    result = {"x": x, "y": y, "lag": lag, "rho": None, "n": 0, "n_eff": None, "ci_low": None, "ci_high": None,
              "p": None,
              "slope": None, "intercept": None, "points": [], "bins": [],
              "x_label": CATALOG[x].label, "x_unit": CATALOG[x].unit,
              "y_label": CATALOG[y].label, "y_unit": CATALOG[y].unit,
              "strength": "none", "derived": is_derived(x, y)}
    if snap.empty:
        return result
    idx, xv, yv = _pairs(snap, x, y, s, e, lag)
    st = _stats(idx, xv, yv, (e - s).days + 1)
    slope, intercept = stats.linear_fit(xv, yv) if st["rho"] is not None else (None, None)
    nd = CATALOG[y].decimals + 3
    result.update({
        "rho": num(st["rho"], 3), "n": st["n"], "n_eff": num(st["n_eff"], 1),
        "ci_low": num(st["ci_low"], 3), "ci_high": num(st["ci_high"], 3),
        "p": sig(st["p"]), "slope": sig(slope, 4), "intercept": num(intercept, nd),
        "strength": stats.strength(st["rho"]),
        "points": [{"t": (s + timedelta(days=int(i))).isoformat(), "x": mval(x, a), "y": mval(y, b)}
                   for i, a, b in zip(idx, xv, yv)],
        "bins": [{"x_low": mval(x, b["x_low"]), "x_high": mval(x, b["x_high"]), "y_mean": mval(y, b["y_mean"]),
                  "n": b["n"]} for b in _bins(xv, yv)],
    })
    return result
