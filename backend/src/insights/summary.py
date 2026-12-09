"""A deterministic, plain-English weekly summary (no LLM involved)."""
from __future__ import annotations

import math
from datetime import date, timedelta
from typing import Dict, List, Optional

import numpy as np

from backend.src.metric_catalog import CATALOG

from . import constants as C
from . import stats
from . import text
from .anomaly import explain, find_anomalies, find_events
from .data import DateLike, Snapshot, as_date, check_range, good_direction, meta, mval, nanmean, pct_change, snapshot
from .tags import day_field, tag_impact

OPENERS = {
    "night.total_sleep": "You slept {v} a night on average",
    "sleep.score": "Your sleep score averaged {v}",
    "readiness.score": "Your readiness averaged {v}",
    "night.average_hrv": "Your HRV averaged {v}",
    "night.lowest_heart_rate": "Your resting heart rate averaged {v}",
    "activity.steps": "You averaged {v} a day",
}
# How a tag's effect is best expressed per metric (default: percent if meaningful, else units).
EFFECT_STYLE = {
    "sleep.score": "delta", "readiness.score": "delta", "activity.score": "delta",
    "night.lowest_heart_rate": "delta", "night.total_sleep": "delta", "night.latency": "delta",
    "night.efficiency": "delta", "readiness.temperature_deviation": "delta", "night.average_breath": "delta",
}


def _compare_words(mid: str, up: bool) -> str:
    if mid == "activity.steps":
        return "more" if up else "fewer"
    if CATALOG[mid].kind == "duration":
        return "more" if up else "less"
    return "above" if up else "below"


def _effect_words(mid: str, up: bool) -> str:
    if mid == "activity.steps":
        return "more" if up else "fewer"
    if CATALOG[mid].kind == "duration":
        return "longer" if up else "shorter"
    return "higher" if up else "lower"


class _Week:
    """Per-metric numbers for the week: mean, previous week, baseline and how notable the gap is."""

    def __init__(self, snap: Snapshot, mid: str, start: date, end: date):
        self.mid = mid
        week = snap.series(mid, start, end)
        prev = snap.series(mid, start - timedelta(days=7), start - timedelta(days=1))
        window = snap.series(mid, start - timedelta(days=C.BASELINE_WINDOW_DAYS), start - timedelta(days=1))
        # This baseline is built here, not by Snapshot.baseline: for a metric whose method changes with the
        # source, values from another era than the week's last day are left out of every statistic.
        for values, first, last in (
            (week, start, end),
            (prev, start - timedelta(days=7), start - timedelta(days=1)),
            (window, start - timedelta(days=C.BASELINE_WINDOW_DAYS), start - timedelta(days=1)),
        ):
            mask = snap.era_mask(mid, first, last, of=end)
            if mask is not None:
                values[mask] = np.nan
        st = stats.window_stats(window[None, :], C.MIN_SCALE.get(mid, 0.0))
        self.n = int((~np.isnan(week)).sum())
        self.mean = nanmean(week)
        self.prev_mean = nanmean(prev)
        enough = st["n"][0] >= C.BASELINE_MIN_VALUES
        self.baseline: Optional[float] = float(st["median"][0]) if enough else None
        scale = float(st["scale"][0])
        self.z: Optional[float] = None
        if self.mean is not None and self.baseline is not None:
            se = scale / math.sqrt(self.n) if scale > 0 else 0.0
            self.z = (self.mean - self.baseline) / se if se > 0 else 0.0

    @property
    def diff(self) -> Optional[float]:
        return None if self.mean is None or self.baseline is None else self.mean - self.baseline

    @property
    def pct(self) -> Optional[float]:
        return pct_change(self.mid, self.mean, self.baseline)

    @property
    def notable(self) -> bool:
        return (self.z is not None and abs(self.z) >= C.SUMMARY_NOTABLE_Z
                and not text.is_negligible(self.mid, self.diff))

    @property
    def good(self) -> Optional[bool]:
        return good_direction(self.mid, self.diff) if self.notable else None

    def row(self) -> dict:
        return {**meta(self.mid), "mean": mval(self.mid, self.mean), "prev_mean": mval(self.mid, self.prev_mean),
                "baseline": mval(self.mid, self.baseline), "pct_vs_baseline": self.pct}

    def sentence(self, style: str) -> Optional[str]:
        if self.mean is None:
            return None
        opener = OPENERS[self.mid].format(v=text.value(self.mid, self.mean))
        if self.baseline is None:
            return opener + "."
        if not self.notable:
            if style == "points":
                return f"{opener}, close to your usual {text.value(self.mid, self.baseline)}."
            return f"{opener}, in line with your usual."
        up = self.diff > 0
        words = _compare_words(self.mid, up)
        if style == "pct" and self.pct is not None:
            size = f"{abs(self.pct):.0f}%"
        else:
            size = text.amount(self.mid, self.diff)
        if words in ("more", "less", "fewer"):
            return f"{opener}, {size} {words} than usual."
        if style == "points":
            return f"{opener}, {size} {words} your usual {text.value(self.mid, self.baseline)}."
        return f"{opener}, {size} {words} your usual."


def _headline(week: Dict[str, _Week], events: List[dict]) -> str:
    kinds = {e["kind"] for e in events}
    if "possible_illness" in kinds:
        return "Your body may have been fighting something this week."
    if "poor_recovery" in kinds:
        return "A tough week for recovery."
    ready, sleep = week["readiness.score"], week["sleep.score"]
    if ready.baseline is None and sleep.baseline is None:
        return "Here's your week. Baselines need a few more weeks of data."
    if ready.good is True:
        return "A strong week: readiness above your usual" + (" and better sleep." if sleep.good is True else ".")
    if ready.good is False:
        return "A tougher week: readiness below your usual" + (" and weaker sleep." if sleep.good is False else ".")
    if sleep.good is False:
        return "Readiness held steady, but sleep dipped this week."
    if sleep.good is True:
        return "A good week for sleep, with readiness close to your usual."
    if "great_recovery" in kinds:
        return "A steady week with a standout recovery day."
    return "A steady week, close to your usual."


def _nights(snap: Snapshot, start: date, end: date, night_tags: Dict[date, List[str]]) -> List[dict]:
    scores = snap.series("sleep.score", start, end)
    total = snap.series("night.total_sleep", start, end)
    valid = np.nonzero(~np.isnan(scores))[0]
    if valid.size < 2:
        return []
    best = int(valid[np.argmax(scores[valid])])
    worst = int(valid[np.argmin(scores[valid])])
    if scores[best] == scores[worst]:
        return []
    out = []
    for kind, i, title in (("best_night", best, "Best night"), ("worst_night", worst, "Toughest night")):
        d = start + timedelta(days=i)
        line = f"{title}: {text.day(d)}, with a sleep score of {scores[i]:.0f}"
        if not np.isnan(total[i]):
            line += f" and {text.value('night.total_sleep', total[i])} of sleep"
        if night_tags.get(d):
            line += f", after {text.join(night_tags[d])}"
        out.append({"kind": kind, "text": line + ".", "day": d.isoformat(), "id": "sleep.score"})
    return out


def _effect_phrase(effect: dict, first: bool) -> str:
    """'your readiness is 13 points lower' (first) / 'your resting heart rate 4 bpm higher' (later)."""
    mid = effect["id"]
    words = _effect_words(mid, effect["diff"] > 0)
    if EFFECT_STYLE.get(mid, "pct") == "pct" and effect["pct"] is not None:
        size = f"{abs(effect['pct']):.0f}%"
    else:
        size = text.amount(mid, effect["diff"])
    if mid == "activity.steps":
        return f"you take {size} {words} steps"
    return f"your {text.name(mid)} {'is ' if first else ''}{size} {words}"


def _tag_lines(snap: Snapshot, start: date, end: date) -> List[dict]:
    tags = snap.tags()
    if tags.empty:
        return []
    logged = tags[(tags["day"] >= start) & (tags["day"] <= end)]
    if logged.empty:
        return []
    counts = logged.groupby("code")["day"].nunique().sort_values(ascending=False)
    labels = dict(zip(logged["code"], logged["label"]))
    history_start = end - timedelta(days=C.SUMMARY_TAG_LOOKBACK_DAYS - 1)
    impact = {t["code"]: t for t in tag_impact(history_start, end)["tags"]}
    out = []
    for code, n in counts.items():
        label, n = labels[code], int(n)
        head = f"You logged {label} {text.times(n)}"
        info = impact.get(code)
        confident = [e for e in (info["effects"] if info else []) if e["confidence"] in ("high", "medium")
                     and e["diff"] and not text.is_negligible(e["id"], e["diff"])]
        confident = confident[:C.SUMMARY_MAX_TAG_EFFECTS]
        if confident:
            phrases = [_effect_phrase(e, k == 0) for k, e in enumerate(confident)]
            when = f"on days with {label}" if day_field(confident[0]["id"]) == "day" else f"after {label}"
            line = f"{head}. Typically, {when}, {text.join(phrases)}."
            out.append({"kind": "tag", "text": line, "id": confident[0]["id"]})
        elif info:
            out.append({"kind": "tag", "text": f"{head}; so far it shows no clear effect on your key metrics."})
        else:
            out.append({"kind": "tag", "text": f"{head}; there isn't enough history yet to tell how it affects you."})
    return out


def _anomaly_lines(snap: Snapshot, start: date, end: date, events: List[dict]) -> List[dict]:
    """The most extreme unusual days not already told by an event; unexplained ones first."""
    found = [a for a in explain(snap, find_anomalies(snap, start, end), events, end) if a["event"] is None]
    found.sort(key=lambda a: (a["explained"], -abs(a["z"])))
    out = []
    for a in found[:C.SUMMARY_MAX_ANOMALIES]:
        mid, d = a["id"], date.fromisoformat(a["day"])
        line = (f"Unusual on {text.day(d)}: {text.name(mid)} {text.value(mid, a['value'])} "
                f"(usual {text.value(mid, a['baseline'])})")
        if a["tags"]:
            line += f", after {text.join(a['tags'])}"
        out.append({"kind": "anomaly", "text": line + ".", "day": a["day"], "id": mid})
    return out


def weekly_summary(week_end: DateLike = None) -> dict:
    """The 7 days ending on week_end (default: the last data day) in a headline and a few sentences."""
    snap = snapshot()
    end = as_date(week_end, "week_end") or snap.last
    if end is None:
        return {"week_start": None, "week_end": None, "headline": "No data yet.", "sentences": [],
                "highlights": [], "metrics": []}
    check_range(end, end, ("week_end", "week_end"))
    start = end - timedelta(days=6)
    snap.ensure(C.KEY_METRICS)
    week = {mid: _Week(snap, mid, start, end) for mid in C.KEY_METRICS}
    result = {"week_start": start.isoformat(), "week_end": end.isoformat(), "headline": "",
              "sentences": [], "highlights": [], "metrics": [w.row() for w in week.values()]}
    if snap.empty or all(w.n == 0 for w in week.values()):
        result["headline"] = "No data for this week."
        return result

    events = find_events(snap, start, end)
    highlights: List[dict] = []
    for mid, style in C.SUMMARY_METRICS:
        line = week[mid].sentence(style)
        if line:
            result["sentences"].append(line)
            if week[mid].notable:
                highlights.append({"kind": "metric", "text": line, "id": mid})
    for ev in events:
        highlights.append({"kind": "event", "text": ev["summary"], "day": ev["start"]})

    highlights += _nights(snap, start, end, snap.night_tags(start, end))
    highlights += _tag_lines(snap, start, end)
    highlights += _anomaly_lines(snap, start, end, events)

    result["sentences"] += [h["text"] for h in highlights if h["kind"] != "metric"]
    result["highlights"] = highlights
    result["headline"] = _headline(week, events)
    return result
