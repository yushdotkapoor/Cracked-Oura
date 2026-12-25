"""
Release 2 of the phone app, built on the server (api/app_routes.py): the Sleep tab, the Trends tab and the
metric-detail screen. The wording, formats and value kinds are app_view's (Today), so every screen reads alike.

    night(day, session)   GET /night/{day|latest}?session=N
    metric(id, end, days) GET /metric/{id}?end=YYYY-MM-DD&days=30|90|365 (health.steps too, and an own score's while shown)
    week(week_end)        GET /week?week_end=YYYY-MM-DD
    metrics()             GET /metrics

Contract 1, for the app's decoder. The key sets are pinned in backend/tests/test_app_release2.py, and
backend/tests/fixtures/app_v1/release2/<endpoint>_<database>.captured.json are real bodies:

- A "usual item" is app_view's item ({id, label, display, value, unit, value_kind}) plus vs_usual, sentence,
  diff, baseline, low, high, usual, good and note. Every number with value_kind "time_of_day" in an item
  (value, baseline, low, high) is hours after local midnight in [0, 24); a usual band across midnight has
  low > high, and `usual` is its display.
- A daily series is {id, start, end, v, low, high}: one entry per day from start to end, null where the day
  has no value (low/high null without enough history). Its time_of_day values are hours after midnight but
  continuous across it: bedtime in [18, 42) (01:30 is 25.5), wake time in [0, 24). format_clock shows them.
- A night series is {start, t, v}: `start` is the local time of its first point, `t` seconds after it,
  ascending, `v` a value or null. A null `v` is a gap: the line breaks there. At most MAX_POINTS points.
  Stages are {start, t, stage} with stage deep, light, rem or awake, and only nights from an Oura export have
  them (null otherwise).
- Later additive keys are expected: own scores will add an `own_scores` block to the night (design WP-OS7).
- Every answer is at most app_view.MAX_ANSWER_BYTES. Imported text (tag names inside week sentences and
  reasons, contributor names) is cut as Today cuts it; every list has a fixed cap.

The Sleep tab's ids (SLEEP_TOTALS, SLEEP_BASELINE_IDS) were ported from the removed web app's sleep/ids.ts;
a test keeps them equal to a copy of its lists.
"""
from __future__ import annotations

import math
from datetime import date, datetime, timedelta
from typing import Any, Dict, List, Optional

from backend.src import app_view, data_api, health, insights
from backend.src.app_view import (CONTRACT, EVENT_NOTES, EVENT_TITLES, MAX_ITEMS, MAX_LABEL, MAX_POINTS,
                                  MAX_SENTENCE, _clip, _finite, _info, _item, clock_from_local,
                                  describe_vs_usual, diff_from_usual, format_metric_text, format_range,
                                  value_kind, vs_usual)
from backend.src.insights.data import snapshot
from backend.src.metric_catalog import CATALOG, HEALTH_STEPS, SHARED

METRIC_DAYS = (30, 90, 365)
SCHEDULE_DAYS = 30
MAX_SESSIONS = 20
WEEK_SENTENCES = 10
WEEK_HIGHLIGHTS = 10
WEEK_EVENTS = 5
WEEK_REASONS = 3
METRICS_WINDOW_DAYS = 365  # /metrics lists a metric with a value in the year up to the last data day
GAP_S = 600  # a step longer than this in a night series is a gap (export detail is every 5 minutes)

# (id, summary key, divisor to the catalogue's unit), as the removed web app's sleep/ids.ts SLEEP_TILES had them
SLEEP_TOTALS = (
    ("night.total_sleep", "total_sleep_s", 3600),
    ("night.deep_sleep", "deep_s", 3600),
    ("night.rem_sleep", "rem_s", 3600),
    ("night.light_sleep", "light_s", 3600),
    ("night.awake_time", "awake_s", 60),
    ("night.efficiency", "efficiency", 1),
    ("night.latency", "latency_s", 60),
    ("night.lowest_heart_rate", "lowest_heart_rate", 1),
    ("night.average_hrv", "average_hrv", 1),
    ("night.average_breath", "average_breath", 1),
)
SLEEP_BASELINE_IDS = ("night.bedtime", "night.wake_time", "sleep.score") + tuple(mid for mid, _, _ in SLEEP_TOTALS)
# A ring night's sleep amounts are estimated from movement and heart rate; its heart rate and HRV are measured.
RING_ESTIMATES = {"night.total_sleep", "night.awake_time", "night.efficiency", "night.latency"}
CATEGORY_LABELS = {"sleep": "Sleep", "readiness": "Readiness", "activity": "Activity", "night": "Night",
                   "body": "Body", "stress": "Stress"}


# --- shared pieces --------------------------------------------------------------------------------

def _clock(mid: str, v: Any, wrap: bool = True) -> Any:
    """A catalogue time_of_day number as hours after midnight (bedtime is 18-based), in [0, 24) if `wrap`."""
    if not _finite(v) or value_kind(mid) != "time_of_day":
        return v
    hours = v % 24  # rounded to 3 decimals, a value can reach 24.0: the next midnight (bedtime's next 18:00)
    if mid == "night.bedtime":
        hours += 18
    return hours % 24 if wrap else hours


def usual_item(mid: str, label: str, value: Any, b: Optional[dict], note: Optional[str] = None) -> dict:
    """An item with where it sits against `b` (a baselines() entry, or None for no comparison)."""
    info = _info(mid)
    b = {**b, "value": value} if b else None
    low, high, base = (b["low"], b["high"], b["baseline"]) if b else (None, None, None)
    return {
        **_item(mid, label, value),
        "vs_usual": vs_usual(b), "sentence": describe_vs_usual(info, b) if b else None,
        "diff": diff_from_usual(info, value, base),
        "baseline": _clock(mid, base), "low": _clock(mid, low), "high": _clock(mid, high),
        "usual": format_range(info, low, high) if low is not None and high is not None else None,
        "good": b and b["good"], "note": note,
    }


def daily_series(mid: str, start: date, end: date, points: Optional[List[dict]] = None) -> dict:
    """The series from insights.baseline_series `points` (read here when not given)."""
    if points is None:
        points = insights.baseline_series(mid, start.isoformat(), end.isoformat())["points"]
    assert len(points) <= MAX_POINTS  # at most 365 days
    return {"id": mid, "start": start.isoformat(), "end": end.isoformat(),
            "v": [_clock(mid, p["v"], False) for p in points],
            "low": [_clock(mid, p["low"], False) for p in points],
            "high": [_clock(mid, p["high"], False) for p in points]}


def _baselines(day: str, ids) -> Dict[str, dict]:
    # allow_own: every caller names its ids itself, and Apple Health's steps are one of them.
    return {b["id"]: b for b in insights.baselines(day, list(ids), allow_own=True)["metrics"]}


# --- /night ------------------------------------------------------------------------------------------

def _offsets(points: List[tuple]) -> tuple:
    """
    (start, [(seconds after start, value)]) of (local time, value) pairs in their stored order, which is UTC order
    (ring/derive.py): sorting by wall time would interleave the hour a DST fall-back repeats. A step back in wall
    time counts as the whole hours it went back, so the seconds keep rising.
    """
    stamped = [(datetime.fromisoformat(t), v) for t, v in points]
    t0 = stamped[0][0]
    out: List[tuple] = []
    shift = 0
    for t, v in stamped:
        off = int((t - t0).total_seconds()) + shift
        if out and off < out[-1][0]:
            back = math.ceil((out[-1][0] - off) / 3600) * 3600
            shift, off = shift + back, off + back
        out.append((off, v))
    return t0.strftime("%Y-%m-%dT%H:%M:%S"), out


def night_series(points: List[dict]) -> Optional[dict]:
    """
    {start, t, v} of [{t, v}], or None with no value. Over MAX_POINTS // 2 points they are averaged into at most
    that many equal time buckets; then a null is put in each step longer than the gap, so at most MAX_POINTS.
    """
    if not any(_finite(p["v"]) for p in points):
        return None
    start, pts = _offsets([(p["t"], p["v"] if _finite(p["v"]) else None) for p in points])
    half, width = MAX_POINTS // 2, 0
    if len(pts) > half:
        width = math.ceil((pts[-1][0] + 1) / half)
        buckets: Dict[int, list] = {}
        for off, v in pts:
            buckets.setdefault(off // width, []).append(v)
        pts = []
        for k in sorted(buckets):
            vs = [v for v in buckets[k] if v is not None]
            pts.append((k * width, sum(vs) / len(vs) if vs else None))
    gap = max(GAP_S, 2 * width)
    t: List[int] = []
    v: List[Optional[float]] = []
    for off, value in pts:
        if t and off - t[-1] > gap and v[-1] is not None:
            t.append((t[-1] + off) // 2)
            v.append(None)
        t.append(off)
        v.append(round(value, 1) if value is not None else None)
    return {"start": start, "t": t, "v": v}


def night_stages(hypnogram: List[dict]) -> Optional[dict]:
    if not hypnogram:
        return None
    start, pts = _offsets([(p["t"], p["stage"]) for p in hypnogram])
    pts = pts[::math.ceil(len(pts) / MAX_POINTS)]
    return {"start": start, "t": [p[0] for p in pts], "stage": [p[1] for p in pts]}


def _session_label(s: dict) -> str:
    return f"{'Main sleep' if s['is_main'] else 'Nap'}, {clock_from_local(s['bedtime_start'])}" \
           f"–{clock_from_local(s['bedtime_end'])}"


def night(day: str, session: Optional[int]) -> dict:
    """
    The Sleep tab for `day` ('latest' or YYYY-MM-DD, already checked) and its session number `session` (None:
    the main one). Raises data_api.NotFound without a night on that day, or without that session.
    """
    found = data_api.get_night(day)
    sessions = found["sessions"][:MAX_SESSIONS]
    if session is None:
        session = next((i for i, s in enumerate(sessions) if s["is_main"]), 0)
    if not 0 <= session < len(sessions):
        raise data_api.NotFound("No such session.")
    s, d = sessions[session], date.fromisoformat(found["day"])
    base = _baselines(found["day"], SLEEP_BASELINE_IDS) if s["is_main"] else {}  # naps aren't compared
    ring = str(s["id"]).startswith("ring-")
    totals = []
    for mid, key, divisor in SLEEP_TOTALS:
        raw = s["summary"][key]
        if raw is None:
            continue
        note = "est." if ring and mid in RING_ESTIMATES else None
        totals.append(usual_item(mid, CATALOG[mid].label, raw / divisor, base.get(mid), note))
    score = base.get("sleep.score")
    schedule = []
    for mid in ("night.bedtime", "night.wake_time"):
        b = base.get(mid)
        item = usual_item(mid, CATALOG[mid].label, b and b["value"], b)
        schedule.append({**item, "series": daily_series(mid, d - timedelta(days=SCHEDULE_DAYS - 1), d)})
    return {
        "contract": CONTRACT,
        "day": found["day"], "prev_day": found["prev_day"], "next_day": found["next_day"],
        "sessions": [{"index": i, "type": x["type"], "label": _session_label(x), "is_main": x["is_main"],
                      "bedtime_start": x["bedtime_start"], "bedtime_end": x["bedtime_end"]}
                     for i, x in enumerate(sessions)],
        "session": {
            "index": session, "type": s["type"], "is_main": s["is_main"], "source": "ring" if ring else "export",
            "bedtime_start": s["bedtime_start"], "bedtime_end": s["bedtime_end"],
            "score": usual_item("sleep.score", "Sleep score", score["value"], score) if score
            and score["value"] is not None else None,
            "totals": totals,
            "heart_rate": night_series(s["heart_rate"]),
            "hrv": night_series(s["hrv"]),
            "stages": night_stages(s["hypnogram"]),
        },
        "schedule": schedule if s["is_main"] else [],
    }


# --- /metric -----------------------------------------------------------------------------------------

def _day_value(mid: str, day: str, v: float) -> dict:
    return {"day": day, "value": _clock(mid, v), "display": format_metric_text(_info(mid), v)}


def _stats(mid: str, start: date, values: List[Any]) -> dict:
    """Best, worst (by higher_is_better; null when neither is better) and the average of the finite values."""
    found = [((start + timedelta(days=i)).isoformat(), v) for i, v in enumerate(values) if _finite(v)]
    if not found:
        return {"best": None, "worst": None, "average": None, "count": 0}
    better = CATALOG[mid].higher_is_better
    best = worst = None
    if better is not None:
        top = max(found, key=lambda x: (x[1], x[0]))  # ties: the latest day
        bottom = max(found, key=lambda x: (-x[1], x[0]))
        best, worst = (top, bottom) if better else (bottom, top)
        best, worst = _day_value(mid, *best), _day_value(mid, *worst)
    mean = _mean(mid, [v for _, v in found])
    return {"best": best, "worst": worst,
            "average": {"value": _clock(mid, mean), "display": format_metric_text(_info(mid), mean)},
            "count": len(found)}


def _mean(mid: str, values: List[float]) -> float:
    """
    The average; a clock time's on the clock face, so that 23:54 and 00:06 average to 00:00, not 12:00. Bedtime is
    stored as hours after 18:00, which is already continuous across midnight, so its average stays the plain one.
    """
    if mid != "night.bedtime" and value_kind(mid) == "time_of_day":
        angles = [v / 24 * 2 * math.pi for v in values]
        sin, cos = sum(map(math.sin, angles)), sum(map(math.cos, angles))
        if abs(sin) > 1e-9 or abs(cos) > 1e-9:  # times spread evenly round the clock have no direction
            return math.atan2(sin, cos) / (2 * math.pi) * 24 % 24
    return sum(values) / len(values)


def _row(cid: str, label: str, value: Any) -> dict:
    return {"id": cid, "label": _clip(label, MAX_LABEL), "value": value,
            "display": app_view.format_number(value, 0) if value is not None else app_view.DASH}


def _contributors(mid: str, day: str) -> List[dict]:
    """
    A score's contributors on `day` as {id, label, value, display}: Oura's (export days only), or an own score's
    (own_scores.component: its label says "(not counted)" where its weight is 0; none while it is hidden).
    """
    if CATALOG[mid].own and mid.endswith("_score"):  # the own calories have no contributors
        try:
            entry = (data_api.get_day(day)["own_scores"] or {}).get(mid[len("own."):-len("_score")])
        except data_api.NotFound:
            return []
        return [_row(c["key"], c["label"], c["score"]) for c in (entry or {}).get("contributors", [])[:MAX_ITEMS]]
    kind = mid.split(".")[0]
    if mid != f"{kind}.score" or kind not in ("sleep", "readiness", "activity"):
        return []
    try:
        found = data_api.get_day(day)["scores"][kind]["contributors"]
    except data_api.NotFound:
        return []
    return [_row(c["id"], c["label"], c["value"]) for c in found[:MAX_ITEMS]]


def metric(mid: str, end: str, days: int) -> dict:
    """
    One metric over `days` days to `end` ('latest' or YYYY-MM-DD, checked) for a catalogue id (checked).
    Raises data_api.NotFound on an empty database. An own score's usual range and history are its own (allow_own).
    """
    own = CATALOG[mid].own
    found = insights.baselines(None if end == "latest" else end, [mid], allow_own=own)
    if found["day"] is None:
        raise data_api.NotFound("No data yet.")
    end_d, b = date.fromisoformat(found["day"]), found["metrics"][0]
    start = end_d - timedelta(days=days - 1)
    m = CATALOG[mid]
    points = insights.baseline_series(mid, start.isoformat(), end_d.isoformat(), allow_own=own)["points"]
    current = usual_item(mid, m.label, b["value"], b)
    if mid == "own.active_calories" and b["value"] is not None:
        note, sentence = app_view.partly_covered(data_api.get_day(end_d.isoformat()))
        if note:
            current.update(note=note, sentence=sentence)
    if mid == HEALTH_STEPS:
        so_far = health.so_far(end_d) if b["value"] is None else None
        if so_far is not None:
            current = {**usual_item(mid, m.label, so_far, None, app_view.SO_FAR_NOTE),
                       "sentence": app_view.SO_FAR_SENTENCE}
        elif b["value"] is not None:
            current["note"] = app_view.HEALTH_NOTE
    values = [p["v"] for p in points]
    if mid == "own.active_calories":  # a day with few hours of data is no worst day (the usual range's own mask)
        snap = snapshot()
        partly = set(snap.partly_covered().tolist())
        values = [None if snap.pos(start) + i in partly else v for i, v in enumerate(values)]
    return {
        "contract": CONTRACT,
        "id": mid, "label": m.label, "category": m.category, "description": m.description,
        "higher_is_better": m.higher_is_better, "end": end_d.isoformat(), "days": days,
        "current": current,
        "series": daily_series(mid, start, end_d, points),
        "stats": _stats(mid, start, values),
        "contributors": _contributors(mid, end_d.isoformat()),
    }


# --- /week -------------------------------------------------------------------------------------------

def _anomaly(a: dict) -> dict:
    info = _info(a["id"])
    reasons = [f"after {_clip(t, MAX_LABEL)}" for t in a["tags"]] + \
        ([EVENT_TITLES.get(a["event"], a["event"]).lower()] if a["event"] else [])
    return {**_item(a["id"], CATALOG[a["id"]].label.replace(" (contributor)", ""), a["value"]),
            "day": a["day"], "baseline": _clock(a["id"], a["baseline"]),
            "usual": f"usual {format_metric_text(info, a['baseline'])}" if a["baseline"] is not None else None,
            "z": a["z"], "direction": a["direction"], "good": a["good"], "reasons": reasons[:WEEK_REASONS]}


def _event(e: dict) -> dict:
    return {"kind": e["kind"], "title": EVENT_TITLES.get(e["kind"], EVENT_TITLES["poor_recovery"]),
            "start": e["start"], "end": e["end"], "days": e["days"], "summary": _clip(e["summary"], MAX_SENTENCE),
            "note": EVENT_NOTES.get(e["kind"])}


def week(week_end: str) -> dict:
    """The 7 days to `week_end` ('latest' or YYYY-MM-DD, checked). Raises data_api.NotFound on an empty database."""
    summary = insights.weekly_summary(None if week_end == "latest" else week_end)
    if summary["week_end"] is None:
        raise data_api.NotFound("No data yet.")
    start, end = summary["week_start"], summary["week_end"]
    found = insights.anomalies(start, end, None, MAX_ITEMS)
    rng = data_api.metrics_overview()["data_range"] or {"first": start, "last": end}
    end_d = date.fromisoformat(end)
    highlights = [{"kind": h["kind"], "text": _clip(h["text"], MAX_SENTENCE), "day": h.get("day"),
                   "id": h.get("id") if h.get("id") in CATALOG else None}
                  for h in summary["highlights"][:WEEK_HIGHLIGHTS]]
    return {
        "contract": CONTRACT,
        "week_start": start, "week_end": end,
        "prev_week_end": (end_d - timedelta(days=7)).isoformat() if start > rng["first"] else None,
        "next_week_end": min(end_d + timedelta(days=7), date.fromisoformat(rng["last"])).isoformat()
        if end < rng["last"] else None,
        "headline": _clip(summary["headline"], MAX_SENTENCE),
        "sentences": [_clip(s, MAX_SENTENCE) for s in summary["sentences"][:WEEK_SENTENCES]],
        "highlights": highlights,
        "events": [_event(e) for e in found["events"][:WEEK_EVENTS]],
        "anomalies": [_anomaly(a) for a in found["anomalies"] if a["id"] in CATALOG][:MAX_ITEMS],
    }


# --- /metrics ----------------------------------------------------------------------------------------

def metrics() -> dict:
    """Every catalogue metric, and Apple Health's steps, with a value in the year to the last data day, grouped, with
    its latest value."""
    overview = data_api.metrics_overview()
    if overview["data_range"] is None:
        raise data_api.NotFound("No data yet.")
    last = overview["data_range"]["last"]
    end = date.fromisoformat(last)
    start = end - timedelta(days=METRICS_WINDOW_DAYS - 1)
    listed = {**SHARED, HEALTH_STEPS: CATALOG[HEALTH_STEPS]}
    latest: Dict[str, str] = {}
    for mid in listed:
        points = insights.baseline_series(mid, start.isoformat(), last, allow_own=True)["points"]
        day = next((p["t"] for p in reversed(points) if p["v"] is not None), None)
        if day is not None:
            latest[mid] = day
    by_day: Dict[str, Dict[str, dict]] = {}
    for day in set(latest.values()):
        by_day[day] = _baselines(day, [mid for mid, d in latest.items() if d == day])
    groups = []
    for category in overview["categories"]:
        items = []
        for mid, m in listed.items():
            if m.category != category or mid not in latest:
                continue
            b = by_day[latest[mid]][mid]
            items.append({**_item(mid, m.label, b["value"]), "day": latest[mid], "vs_usual": vs_usual(b),
                          "good": b["good"]})
        if items:
            groups.append({"category": category, "label": CATEGORY_LABELS.get(category, category.capitalize()),
                           "metrics": items})
    return {"contract": CONTRACT, "day": last, "groups": groups}
