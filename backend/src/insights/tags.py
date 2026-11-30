"""
Tag impact: how days after a tag differ from comparable days without it.

Two adjustments keep the comparison honest on real data:
- days inside a detected possible_illness event are left out on both sides (being ill moves
  every metric and would otherwise be credited to whatever tags happened to be logged), except
  for tags that are about being ill;
- tag days are compared with tag-free days of the same weekday, weighted by the tag days'
  weekday mix (a tag logged mostly on Sundays is compared with other Sundays).
The plain, unadjusted difference is kept as `raw_diff`.
"""
from __future__ import annotations

import copy
import math
import re
import zlib
from datetime import date, timedelta
from typing import Dict, List, Optional

import numpy as np

from backend.src.metric_catalog import CATALOG, tag_label

from . import constants as C
from . import stats
from .anomaly import illness_days
from .data import DateLike, Snapshot, days, good_direction, meta, metric_ids, mval, nanmean, num, pct_change, \
    resolve_range, snapshot

_SICK = re.compile(C.SICK_TAG_PATTERN)


def day_field(mid: str) -> str:
    """Which day of a tag event a metric reflects: 'night_day' (the night after) or 'day'."""
    return C.TAG_DAY_FIELD.get(CATALOG[mid].category, C.TAG_DEFAULT_DAY_FIELD)


def is_sick_tag(code: Optional[str], label: Optional[str]) -> bool:
    """True for tags about being ill (Sick, Fever, Flu, ...): illness days are what they describe."""
    return bool(_SICK.search(f"{code or ''} {label or ''}".lower().replace("_", " ")))


def confidence(n_with: int, ci_low, ci_high, g) -> str:
    excludes_zero = ci_low is not None and ci_high is not None and (ci_low > 0 or ci_high < 0)
    if not excludes_zero:
        return "low"
    if n_with >= C.HIGH_CONFIDENCE_MIN_N and g is not None and abs(g) >= C.HIGH_CONFIDENCE_MIN_G:
        return "high"
    return "medium"


def _effects(code: str, events, ids: List[str], start: date, end: date, window_days: List[date],
             values: Dict[str, np.ndarray], excluded: np.ndarray) -> List[dict]:
    strata = (np.array([d.weekday() for d in window_days]) if C.TAG_STRATIFY_BY_WEEKDAY
              else np.zeros(len(window_days), dtype=int))
    keep = ~excluded
    out = []
    for f_index, field in enumerate(("night_day", "day")):
        mids = [m for m in ids if day_field(m) == field]
        if not mids:
            continue
        affected = {d for d in events[field] if start <= d <= end}
        with_mask = np.array([d in affected for d in window_days], dtype=bool)
        if not with_mask.any():
            continue
        matrix = np.column_stack([values[m] for m in mids])  # days x metrics
        w_sel, o_sel = with_mask & keep, ~with_mask & keep
        w_rows, o_rows = matrix[w_sel], matrix[o_sel]
        rng = np.random.default_rng([C.BOOTSTRAP_SEED, zlib.crc32(code.encode()), f_index])
        est = stats.stratified_effect(w_rows, strata[w_sel], o_rows, strata[o_sel], rng)
        for j, mid in enumerate(mids):
            n_with, n_without = int(est["n_with"][j]), int(est["n_without"][j])
            if n_with < C.TAG_MIN_VALUES or n_without < C.TAG_MIN_VALUES:
                continue
            a = w_rows[est["with_used"][:, j], j]
            b = o_rows[est["without_used"][:, j], j]
            diff = float(est["diff"][j])
            with_mean, without_mean = float(est["with_mean"][j]), float(est["without_mean"][j])
            g = stats.standardised_difference(diff, a, b)
            lo, hi = num(est["ci_low"][j], 6), num(est["ci_high"][j], 6)
            raw_w, raw_o = nanmean(matrix[with_mask, j]), nanmean(matrix[~with_mask, j])
            out.append({
                **meta(mid),
                "with_mean": mval(mid, with_mean),
                "without_mean": mval(mid, without_mean),
                "diff": mval(mid, diff),
                "raw_diff": mval(mid, raw_w - raw_o) if raw_w is not None and raw_o is not None else None,
                "pct": pct_change(mid, with_mean, without_mean),
                "effect_size": num(g, 2),
                "ci_low": mval(mid, lo),
                "ci_high": mval(mid, hi),
                "n_with": n_with,
                "n_without": n_without,
                "confidence": confidence(n_with, lo, hi, g),
                "good": good_direction(mid, diff),
            })
    out.sort(key=lambda e: (e["effect_size"] is None, -abs(e["effect_size"] or 0.0), e["id"]))
    return out


def compute_tag_impact(snap: Snapshot, start: date, end: date, ids: List[str]) -> List[dict]:
    """The `tags` list of tag_impact for an already-resolved window (cached per data version)."""
    def compute() -> List[dict]:
        if snap.empty:
            return []
        tags = snap.tags()
        if tags.empty:
            return []
        logged = tags[(tags["day"] >= start) & (tags["day"] <= end)]
        if logged.empty:
            return []
        snap.ensure(ids)
        window_days = days(start, end)
        values = {m: snap.series(m, start, end) for m in ids}
        ill = illness_days(snap, start, end) if C.TAG_EXCLUDE_ILLNESS else set()
        ill_mask = np.array([d in ill for d in window_days], dtype=bool)
        no_mask = np.zeros(len(window_days), dtype=bool)
        out = []
        for code, group in tags.groupby("code", sort=True):
            count = int(logged.loc[logged["code"] == code, "day"].nunique())
            if count < C.TAG_MIN_OCCURRENCES:
                continue
            label = str(group["label"].iloc[0]) if len(group) else tag_label(code)
            excluded = no_mask if is_sick_tag(code, label) else ill_mask
            out.append({
                "code": code,
                "label": label,
                "count": count,
                "excluded_days": int(excluded.sum()),
                "effects": _effects(code, group, ids, start, end, window_days, values, excluded),
            })
        out.sort(key=lambda t: (-t["count"], t["label"]))
        return out

    return snap.memo(("tag_impact", start, end, tuple(ids)), compute)


def tag_profile(snap: Snapshot, end: date) -> Dict[str, Dict[str, int]]:
    """code -> {metric id: +1 / -1} for medium/high-confidence key-metric effects over the year to `end`."""
    def compute() -> Dict[str, Dict[str, int]]:
        start = end - timedelta(days=C.ANOMALY_TAG_LOOKBACK_DAYS - 1)
        return {t["code"]: {e["id"]: int(math.copysign(1, e["diff"])) for e in t["effects"]
                            if e["confidence"] in ("high", "medium") and e["diff"]}
                for t in compute_tag_impact(snap, start, end, list(C.KEY_METRICS))}

    return snap.memo(("tag_profile", end), compute)


def tag_impact(start: DateLike = None, end: DateLike = None, ids=None) -> dict:
    """
    For every tag logged on at least 3 days in [start, end]: each metric on affected days (the night
    after for sleep/readiness/body metrics, the same day for activity) against tag-free days of the
    same weekday, illness days left out; Hedges' g, a bootstrap 95% interval, a confidence level and
    the unadjusted difference (`raw_diff`).
    """
    snap = snapshot()
    ids = metric_ids(ids)
    s, e = resolve_range(snap, start, end, C.DEFAULT_WINDOW_DAYS)
    return {"tags": copy.deepcopy(compute_tag_impact(snap, s, e, ids))}
