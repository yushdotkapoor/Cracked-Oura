"""Unusual days (single-metric outliers) and multi-day events (possible illness, recovery dips/peaks)."""
from __future__ import annotations

import copy
import warnings
from datetime import date, timedelta
from typing import Dict, List, Optional, Set, Tuple

import numpy as np

from . import constants as C
from . import text
from .data import DateLike, Snapshot, as_float, as_int, good_direction, meta, mval, num, resolve_range, snapshot

TEMP = "readiness.temperature_deviation"
HRV = "night.average_hrv"
RHR = "night.lowest_heart_rate"
READINESS = "readiness.score"

# Oura's own calculations, and the same quantities computed from the ring's raw readings
# (raw_metrics.py) that stand in on days Oura's value is missing.
RAW_FALLBACKS = {TEMP: "body.skin_temp_deviation", RHR: "night.lowest_hr_raw"}
RAW_IDS = tuple(RAW_FALLBACKS.values())


def _merge(primary: Dict[str, np.ndarray], fallback: Dict[str, np.ndarray]) -> Dict[str, np.ndarray]:
    """
    Baseline stats of one of Oura's metrics with the raw-derived stand-in's stats on the days
    Oura's value is missing. `fallback_used` marks those days. Each part keeps its own baseline,
    so z-scores stay comparable.
    """
    use = np.isnan(primary["value"]) & ~np.isnan(fallback["value"])
    merged = {k: np.where(use, fallback[k], primary[k]) if k in fallback else v for k, v in primary.items()}
    merged["fallback_used"] = use
    return merged


def _event_stats(snap: Snapshot, ids, start: date, end: date) -> Dict[str, Dict[str, np.ndarray]]:
    """Baseline stats for the listed metrics in [start, end], with raw fallbacks merged in."""
    ids = list(ids)
    snap.ensure(ids + [RAW_FALLBACKS[m] for m in ids if m in RAW_FALLBACKS])
    stats = {mid: snap.baseline(mid, start, end) for mid in ids}
    for mid, raw in RAW_FALLBACKS.items():
        if mid in stats:
            stats[mid] = _merge(stats[mid], snap.baseline(raw, start, end))
    return stats


def _recovery_z(stats: Dict[str, Dict[str, np.ndarray]]) -> Tuple[np.ndarray, np.ndarray]:
    """
    Readiness z per day, or, where Oura's readiness is missing, the mean of the HRV z and the
    inverted resting-heart-rate z (both measured). Returns (z, True where the stand-in was used).
    """
    ready = stats[READINESS]["z"]
    pair = np.vstack([stats[HRV]["z"], -stats[RHR]["z"]])
    with np.errstate(invalid="ignore"), warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)  # all-NaN days give NaN, as intended
        composite = np.nanmean(pair, axis=0)
    use = np.isnan(ready) & ~np.isnan(composite)
    return np.where(use, composite, ready), use


def _shown_id(stats: Dict[str, Dict[str, np.ndarray]], mid: str, i0: int, i1: int) -> str:
    """The metric an event points at: Oura's, unless the raw stand-in supplied most of its days."""
    used = stats[mid].get("fallback_used")
    if used is not None and mid in RAW_FALLBACKS and used[i0:i1 + 1].mean() > 0.5:
        return RAW_FALLBACKS[mid]
    return mid


def _runs(mask: np.ndarray, min_len: int) -> List[Tuple[int, int]]:
    """Inclusive (first, last) index pairs of consecutive True values at least min_len long."""
    if mask.size == 0:
        return []
    padded = np.r_[False, mask, False].astype(np.int8)
    edges = np.diff(padded)
    starts = np.nonzero(edges == 1)[0]
    ends = np.nonzero(edges == -1)[0] - 1
    return [(int(a), int(b)) for a, b in zip(starts, ends) if b - a + 1 >= min_len]


def find_anomalies(snap: Snapshot, start: date, end: date, min_z: float = C.ANOMALY_Z) -> List[dict]:
    """Key-metric days with |robust z| >= min_z, most recent first (not yet explained)."""
    out = []
    if snap.empty:
        return out
    snap.ensure(C.KEY_METRICS)
    for mid in C.KEY_METRICS:
        st = snap.baseline(mid, start, end)
        z = st["z"]
        for i in np.nonzero(np.abs(np.nan_to_num(z)) >= min_z)[0]:
            zi = float(z[i])
            out.append({
                "day": (start + timedelta(days=int(i))).isoformat(),
                **meta(mid),
                "value": mval(mid, st["value"][i]),
                "baseline": mval(mid, st["median"][i]),
                "z": num(zi, 2),
                "direction": "up" if zi > 0 else "down",
                "good": good_direction(mid, zi),
            })
    out.sort(key=lambda a: (a["day"], abs(a["z"])), reverse=True)
    return out


def _illness_runs(stats: Dict[str, Dict[str, np.ndarray]]) -> List[Tuple[int, int]]:
    """possible_illness: temperature >= +0.4 °C and (HRV z <= -1.5 or lowest HR z >= 1.5), 2+ days in a row."""
    with np.errstate(invalid="ignore"):
        ill = (stats[TEMP]["value"] >= C.ILLNESS_TEMP_C) & (
            (stats[HRV]["z"] <= C.ILLNESS_HRV_Z) | (stats[RHR]["z"] >= C.ILLNESS_RHR_Z))
    return _runs(ill, C.ILLNESS_MIN_DAYS)


def illness_days(snap: Snapshot, start: date, end: date) -> Set[date]:
    """Days in [start, end] that belong to a possible_illness event (cached per data version)."""
    def compute() -> Set[date]:
        if snap.empty:
            return set()
        s2 = max(start - timedelta(days=C.EVENT_LOOKAROUND_DAYS), snap.first)
        e2 = min(end + timedelta(days=C.EVENT_LOOKAROUND_DAYS), snap.last)
        if s2 > e2:
            return set()
        stats = _event_stats(snap, (TEMP, HRV, RHR), s2, e2)
        found = set()
        for i0, i1 in _illness_runs(stats):
            for i in range(i0, i1 + 1):
                d = s2 + timedelta(days=i)
                if start <= d <= end:
                    found.add(d)
        return found

    return snap.memo(("illness_days", start, end), compute)


def _usual(stats: Dict[str, Dict[str, np.ndarray]], mid: str, i0: int, i1: int) -> Tuple[float, float, float]:
    """(mean value over the event, the baseline median on its first day, mean z over the event)."""
    st = stats[mid]
    vals = st["value"][i0:i1 + 1]
    zs = st["z"][i0:i1 + 1]
    mean = float(np.nanmean(vals)) if np.any(~np.isnan(vals)) else np.nan
    mean_z = float(np.nanmean(zs)) if np.any(~np.isnan(zs)) else np.nan
    return mean, float(st["median"][i0]), mean_z


def _illness_summary(stats, temp, i0: int, i1: int, first: date, last: date) -> Tuple[str, List[str]]:
    k = i1 - i0 + 1
    peak = float(np.nanmax(temp[i0:i1 + 1]))
    parts = [f"body temperature up to {text.value(TEMP, peak)}"]
    metrics = [_shown_id(stats, TEMP, i0, i1)]
    hrv_mean, hrv_base, hrv_z = _usual(stats, HRV, i0, i1)
    if np.isfinite(hrv_z) and hrv_z <= -C.EVENT_CONTEXT_Z and hrv_base > 0:
        parts.append(f"HRV {abs(hrv_mean - hrv_base) / hrv_base * 100:.0f}% below usual")
        metrics.append(HRV)
    rhr_mean, rhr_base, rhr_z = _usual(stats, RHR, i0, i1)
    if np.isfinite(rhr_z) and rhr_z >= C.EVENT_CONTEXT_Z:
        parts.append(f"resting heart rate {text.amount(RHR, rhr_mean - rhr_base)} above usual")
        metrics.append(_shown_id(stats, RHR, i0, i1))
    summary = f"Possible illness on {text.span(first, last)} ({k} days): {text.join(parts)}."
    return summary, metrics


def _context(stats, i0: int, i1: int, worse: bool, skip: Tuple[str, ...]) -> List[str]:
    """Other key metrics that were clearly off in the same direction during an event."""
    found = []
    for mid in C.KEY_METRICS:
        if mid in skip or mid not in (text.WORSE if worse else text.BETTER):
            continue
        _, _, mean_z = _usual(stats, mid, i0, i1)
        if not np.isfinite(mean_z) or abs(mean_z) < C.EVENT_CONTEXT_Z:
            continue
        if good_direction(mid, mean_z) is (not worse):
            found.append((abs(mean_z), mid))
    return [mid for _, mid in sorted(found, reverse=True)[:3]]


def _measured_recovery_summary(stats, kind: str, i0: int, i1: int, first: date,
                               last: date) -> Tuple[str, List[str]]:
    """The recovery summary from HRV and resting heart rate, for events found without Oura's readiness."""
    worse = kind == "poor_recovery"
    parts, metrics = [], []
    for mid in (HRV, RHR):
        mean, base, _ = _usual(stats, mid, i0, i1)
        if np.isfinite(mean) and np.isfinite(base):
            parts.append(f"{text.name(mid)} {text.value(mid, mean)} (usual {text.value(mid, base)})")
            metrics.append(_shown_id(stats, mid, i0, i1))
    context = _context(stats, i0, i1, worse=worse, skip=(READINESS, HRV, RHR, TEMP))
    if worse:
        summary = f"Recovery stayed well below your usual on {text.span(first, last)}"
        if parts:
            summary += f": {text.join(parts)}"
        if context:
            summary += f", with {text.join(text.WORSE[m] for m in context)}"
        return summary + ".", [*metrics, *context]
    summary = f"Great recovery on {text.span(first, last)}"
    if parts:
        summary += f": {text.join(parts)}"
    return summary + ".", [*metrics, *context]


def _recovery_summary(stats, kind: str, i0: int, i1: int, first: date, last: date) -> Tuple[str, List[str]]:
    k = i1 - i0 + 1
    r_mean, r_base, _ = _usual(stats, READINESS, i0, i1)
    if not (np.isfinite(r_mean) and np.isfinite(r_base)):
        return _measured_recovery_summary(stats, kind, i0, i1, first, last)
    if kind == "poor_recovery":
        context = _context(stats, i0, i1, worse=True, skip=(READINESS, TEMP))
        summary = (f"Readiness stayed well below your usual on {text.span(first, last)}, averaging "
                   f"{r_mean:.0f} against a usual {r_base:.0f}")
        if context:
            summary += f", with {text.join(text.WORSE[m] for m in context)}"
        return summary + ".", [READINESS, *context]
    h_mean, h_base, _ = _usual(stats, HRV, i0, i1)
    verb = "was" if k == 1 else "averaged"
    summary = (f"Great recovery on {text.span(first, last)}: readiness {verb} {r_mean:.0f} (usual {r_base:.0f}) "
               f"and HRV {text.value(HRV, h_mean)} (usual {text.value(HRV, h_base)}).")
    context = _context(stats, i0, i1, worse=False, skip=(READINESS, HRV, TEMP))
    return summary, [READINESS, HRV, *context]


def find_events(snap: Snapshot, start: date, end: date) -> List[dict]:
    """Multi-day patterns overlapping [start, end] (detected on a slightly wider window)."""
    if snap.empty:
        return []
    s2 = max(start - timedelta(days=C.EVENT_LOOKAROUND_DAYS), snap.first)
    e2 = min(end + timedelta(days=C.EVENT_LOOKAROUND_DAYS), snap.last)
    if s2 > e2:
        return []
    stats = _event_stats(snap, C.KEY_METRICS, s2, e2)
    temp = stats[TEMP]["value"]
    hrv_z = stats[HRV]["z"]
    ready_z, _ = _recovery_z(stats)
    ill_runs = _illness_runs(stats)
    with np.errstate(invalid="ignore"):
        in_illness = np.zeros(temp.size, dtype=bool)
        for a, b in ill_runs:
            in_illness[a:b + 1] = True
        poor = (ready_z <= C.POOR_RECOVERY_Z) & ~in_illness
        great = (ready_z >= C.GREAT_RECOVERY_READINESS_Z) & (hrv_z >= C.GREAT_RECOVERY_HRV_Z) & ~in_illness

    found = [("possible_illness", r) for r in ill_runs]
    found += [("poor_recovery", r) for r in _runs(poor, C.POOR_RECOVERY_MIN_DAYS)]
    found += [("great_recovery", r) for r in _runs(great, C.GREAT_RECOVERY_MIN_DAYS)]

    events = []
    for kind, (i0, i1) in found:
        first, last = s2 + timedelta(days=i0), s2 + timedelta(days=i1)
        if last < start or first > end:
            continue
        if kind == "possible_illness":
            summary, metrics = _illness_summary(stats, temp, i0, i1, first, last)
        else:
            summary, metrics = _recovery_summary(stats, kind, i0, i1, first, last)
            labels = sorted({label for ls in snap.night_tags(first, last).values() for label in ls})
            if labels:
                summary = summary[:-1] + f", after {text.join(labels)}."
        events.append({"kind": kind, "start": first.isoformat(), "end": last.isoformat(), "days": i1 - i0 + 1,
                       "metrics": metrics, "summary": summary})
    events.sort(key=lambda e: e["start"], reverse=True)
    return events


def _event_for(anomaly: dict, events: List[dict]) -> Optional[str]:
    """The kind of a multi-day event that accounts for this anomaly, if any."""
    for ev in events:
        if not ev["start"] <= anomaly["day"] <= ev["end"]:
            continue
        if anomaly["id"] in ev["metrics"]:
            return ev["kind"]
        # Illness pushes every metric the wrong way (or to neutral extremes like breathing rate).
        if ev["kind"] == "possible_illness" and anomaly["good"] is not True:
            return ev["kind"]
    return None


def explain(snap: Snapshot, found: List[dict], events: List[dict], end: date) -> List[dict]:
    """
    Adds `tags` (tags on that day/night that plausibly explain the anomaly), `event` (the kind of a
    multi-day event covering it) and `explained` to each anomaly. A tag explains an anomaly when it
    is about being ill, or when over the past year it has a medium/high-confidence effect on that
    metric in the same direction.
    """
    from .tags import day_field, is_sick_tag, tag_profile  # late import: tags uses illness_days

    if not found:
        return found
    profile = tag_profile(snap, end)
    first = min(date.fromisoformat(a["day"]) for a in found)
    by_field = {f: snap.tags_by_day(f, first, end) for f in ("day", "night_day")}
    for a in found:
        d = date.fromisoformat(a["day"])
        sign = 1 if a["direction"] == "up" else -1
        labels = []
        for code, label in by_field[day_field(a["id"])].get(d, []):
            effect = profile.get(code, {}).get(a["id"])
            if is_sick_tag(code, label) or (effect is not None and effect == sign):
                if label not in labels:
                    labels.append(label)
        a["tags"] = labels
        a["event"] = _event_for(a, events)
        a["explained"] = bool(labels) or a["event"] is not None
    return found


def anomalies(start: DateLike = None, end: DateLike = None, min_z=None, limit=None) -> dict:
    """
    Key-metric days with |robust z| >= min_z (default 2.5) and multi-day events. Anomalies are
    annotated with what plausibly explains them and ranked unexplained first, then by |z|;
    `limit` (default 50) caps the list, `counts` covers all of them.
    """
    min_z = as_float(min_z, "min_z", C.ANOMALY_Z, *C.ANOMALY_MIN_Z_RANGE)
    limit = as_int(limit, "limit", C.ANOMALY_DEFAULT_LIMIT, 1, C.ANOMALY_MAX_LIMIT)
    snap = snapshot()
    s, e = resolve_range(snap, start, end, C.ANOMALY_WINDOW_DAYS)
    events = find_events(snap, s, e)
    found = explain(snap, find_anomalies(snap, s, e, min_z), events, e)
    found.sort(key=lambda a: (a["explained"], -abs(a["z"])))  # stable: most recent first among ties
    explained = sum(a["explained"] for a in found)
    return {
        "anomalies": copy.deepcopy(found[:limit]),
        "events": events,
        "counts": {"total": len(found), "explained": explained, "unexplained": len(found) - explained},
    }
