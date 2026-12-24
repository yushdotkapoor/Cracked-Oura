"""
The Today screen of the phone app, built on the server (GET /api/app/v1/today, api/app_routes.py).

The server owns the display choices so the phone only decodes and draws: which tiles (TODAY_TILES and
TILE_FALLBACK), the vs-usual category and sentences, and every value string. They were ported from the
removed web app (its today/data.ts, drilldown/format.ts, drilldown/describe.ts and today/text.ts); this module
is now their only source. backend/tests/fixtures/app_v1/wording_cases.json holds the expected strings. Numbers
are rounded as JavaScript does (Intl.NumberFormat and Math.round), not as Python's round() does, so 52.5 ms
reads "53 ms", as it did on the web.

Data is read through data_api, the insights engine and ring.service.freshness() (no key or device file).

Contract 1, for the app's decoder:
- `verdict` is the only section kind that is always sent. Every other kind is optional (today the server
  also always sends night, tiles and week; alerts, tags and workouts only when they have something), and the
  `tiles` section's items may be empty (a day with data but no tile with a value in 30 days).
- Every item with value_kind "time_of_day" carries hours after local midnight, in [0, 24), and its display
  is format_clock(value). The catalogue's night.bedtime is hours after 18:00: it is converted here (_item),
  and any later endpoint must convert it too.
- A verdict score that is our own (own_scores.py, only once the owner shows it, only where Oura's is missing) has
  id "own.<kind>_score", the label "Sleep (own)" or "Readiness (own)", its own usual range, and two more keys:
  "source": "own" and "note", why it is missing or that it is calibrating (else null). Oura's scores have neither key.
- Our own calories and detected workouts (energy.py, only once the owner shows them) are two more tiles, ids
  "own.active_calories" and "own.total_calories" with the note OWN_NOTE (active calories of a partly covered day
  also say from how many hours, and are not compared with the usual range), and workouts items with "source": "own"
  and OWN_NOTE in their label. Workouts of Oura's on the day win: ours are then left out.
- Apple Health (health.py): on a day without Oura steps the steps tile has the id "health.steps", its own usual range
  and the note HEALTH_NOTE; a day that was not over when the phone sent it says so and is not compared. Its workouts
  are items with "source": "health" and "(Apple Health)" in their label; one workout that several sources hold is one
  item, Oura's before Health's before ours.
- An answer is at most MAX_ANSWER_BYTES. Imported text (tag and workout names, and the sentences insights builds
  from them) is cut to MAX_LABEL or MAX_SENTENCE, ending in "…". If the answer is still over, a section of
  TEXT_SECTIONS is sent as {"kind", "fallback"} only, which the app shows as that one line of text.
"""
from __future__ import annotations

import json
import math
import re
from datetime import date, datetime, timedelta
from decimal import ROUND_FLOOR, ROUND_HALF_UP, Decimal
from typing import Any, Dict, List, Optional

from backend.src import data_api, energy, insights
from backend.src.insights import text
from backend.src.metric_catalog import CATALOG, HEALTH_STEPS

CONTRACT = 1
SPARK_DAYS = 30
MAX_POINTS = 400   # per series; /today's only series are the 30-day sparklines
MAX_ITEMS = 20     # anomalies, tags and workouts in one list
ALERTS = 5         # the "stood out" anomalies shown
MAX_LABEL = 80     # bytes of one imported name as sent (_json_bytes)
MAX_SENTENCE = 480  # the same, of one sentence that repeats imported names
# The size target of docs/dev/app-today-timing.md, about three times a full day's answer; the app refuses 512 KiB.
MAX_ANSWER_BYTES = 40 * 1024
# The sections whose size depends on imported text. The others hold numbers and fixed words: they always fit.
TEXT_SECTIONS = ("alerts", "week", "tags", "workouts")

TODAY_TILES = (
    "night.average_hrv",
    "night.lowest_heart_rate",
    "night.total_sleep",
    "night.deep_sleep",
    "night.rem_sleep",
    "night.efficiency",
    "night.latency",
    "readiness.temperature_deviation",
    "night.average_breath",
    "activity.steps",
)
# A tile's stand-in when its own value is missing: a ring-only day has no Oura temperature deviation.
TILE_FALLBACK = {"readiness.temperature_deviation": "body.skin_temp_deviation"}
# shortLabel() of drilldown/metrics.ts for the tiles.
TILE_LABELS = {
    "night.average_hrv": "HRV",
    "night.lowest_heart_rate": "Resting HR",
    "night.total_sleep": "Total sleep",
    "night.deep_sleep": "Deep sleep",
    "night.rem_sleep": "REM sleep",
    "night.efficiency": "Efficiency",
    "night.latency": "Fell asleep in",
    "readiness.temperature_deviation": "Temperature",
    "night.average_breath": "Breathing rate",
    "activity.steps": "Steps",
}
OTHER_LABELS = {HEALTH_STEPS: "Steps", "own.active_calories": "Active calories", "own.total_calories": "Total calories"}
OWN_NOTE = "Our own estimate"
HEALTH_NOTE = "From Apple Health"
SO_FAR_NOTE = f"{HEALTH_NOTE}, so far"
SO_FAR_SENTENCE = "The day was not over when your phone sent this, so it is not compared with your usual range."
SCORES = (("sleep", "sleep.score", "Sleep"), ("readiness", "readiness.score", "Readiness"),
          ("activity", "activity.score", "Activity"))
# What the verdict uses when Oura's scores are missing (ScoreHero.tsx MEASURED).
MEASURED = (("night.total_sleep", "sleep time"), ("night.average_hrv", "HRV"),
            ("night.lowest_heart_rate", "resting heart rate"))
RESILIENCE = ("limited", "adequate", "solid", "strong", "exceptional")
EVENT_TITLES = {"possible_illness": "Possible illness", "poor_recovery": "Recovery has been low",
                "great_recovery": "Great recovery"}
EVENT_NOTES = {"possible_illness": "A pattern in your data, not a diagnosis. If you feel unwell, rest and look "
                                   "after yourself."}

MINUS = "−"
DASH = "–"


# --- format.ts --------------------------------------------------------------------------------------

def _finite(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def _js_round(x: float) -> int:
    """Math.round: the nearest integer, halves towards +infinity, on the exact value."""
    return int((Decimal(x) + Decimal("0.5")).to_integral_value(rounding=ROUND_FLOOR))


def format_number(v: float, decimals: int = 0) -> str:
    """
    formatNumber: en-US grouping, a real minus sign, never '-0'. Intl rounds the shortest decimal that reads
    back as the float (96.55, not 96.5499...) half away from zero: 96.55 -> '96.6', 52.5 -> '53'.
    """
    if not _finite(v):
        return DASH
    d = max(0, min(4, decimals))
    out = f"{Decimal(repr(float(v))).quantize(Decimal(1).scaleb(-d), rounding=ROUND_HALF_UP):,.{d}f}"
    if re.fullmatch(r"-0([.,]0+)?", out):
        return out[1:]
    return out.replace("-", MINUS, 1)


def format_signed(v: float, decimals: int = 0) -> str:
    magnitude = format_number(abs(v), decimals)
    if magnitude == format_number(0, decimals):
        return magnitude
    return ("+" if v > 0 else MINUS) + magnitude


def format_hm(minutes: float) -> str:
    """'7h 24m', '45m', '0m' from minutes."""
    if not _finite(minutes):
        return DASH
    total = _js_round(abs(minutes))
    h, m = divmod(total, 60)
    sign = MINUS if minutes < 0 and total > 0 else ""
    if h == 0:
        return f"{sign}{m}m"
    return f"{sign}{h}h {m}m" if m else f"{sign}{h}h"


def format_clock(hours_after_midnight: float) -> str:
    if not _finite(hours_after_midnight):
        return DASH
    minutes = _js_round(hours_after_midnight * 60) % 1440
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def clock_from_local(t: Optional[str]) -> str:
    """'23:05' from a local 'YYYY-MM-DDTHH:MM:SS'."""
    return t[11:16] if isinstance(t, str) and len(t) >= 16 and t[10] == "T" else DASH


def _is_temperature(mid: str) -> bool:
    return "temperature_deviation" in mid or "skin_temp_deviation" in mid


def _info(mid: str) -> Dict[str, Any]:
    m = CATALOG[mid]
    return {"id": m.id, "unit": m.unit, "kind": m.kind, "decimals": m.decimals}


def format_metric(info: Dict[str, Any], v: Any) -> tuple:
    """formatMetric: (value, unit) for a value in the metric's display unit."""
    if not _finite(v):
        return DASH, ""
    mid, unit, kind, decimals = info["id"], info["unit"], info["kind"], info["decimals"]
    if kind == "time_of_day":
        return format_clock(18 + v if mid == "night.bedtime" or mid.endswith(".bedtime") else v), ""
    if kind == "duration":
        if unit == "h":
            return format_hm(v * 60), ""
        if unit == "min":
            return (format_hm(v), "") if v >= 60 else (format_number(v, 0), "min")
        if unit == "s":
            return format_hm(v / 60), ""
    if kind == "ordinal" and mid == "stress.resilience_level":
        i = _js_round(v) - 1
        if 0 <= i < len(RESILIENCE):
            return RESILIENCE[i].capitalize(), ""
    if _is_temperature(mid):
        return format_signed(v, min(2, decimals or 2)), unit or "°C"
    if kind == "score":
        return format_number(v, 0), ""
    return format_number(v, decimals or 0), unit or ""


def _with_unit(value: str, unit: str) -> str:
    if not unit or value == DASH:
        return value
    return f"{value}{unit}" if unit == "%" or unit[0] in "°/" else f"{value} {unit}"


def format_metric_text(info: Dict[str, Any], v: Any) -> str:
    """'52 ms', '96%', '7h 24m', '+0.22°C'."""
    return _with_unit(*format_metric(info, v))


def format_range(info: Dict[str, Any], low: Any, high: Any) -> str:
    """'49–59 ms' / '22:51–23:40' / '7h–7h 46m'."""
    if not _finite(low) or not _finite(high):
        return DASH
    (a, _), (b, unit) = format_metric(info, low), format_metric(info, high)
    return _with_unit(f"{a}{DASH}{b}", unit)


def _diff_parts(info: Dict[str, Any], diff: float) -> tuple:
    """diffParts: (value, suffix, decimals) of a difference in natural units."""
    unit, kind, decimals = info["unit"], info["kind"], info["decimals"] or 0
    if kind == "time_of_day":
        return diff * 60, " min", 0
    if kind == "duration" and unit == "h":
        return diff * 60, "m", 0
    if kind == "duration" and unit == "min":
        return diff, " min", 0
    if _is_temperature(info["id"]):
        return diff, "°C", 2
    if kind == "score" or not unit:
        return diff, "", 0
    if unit == "%" or unit.startswith("/"):
        return diff, unit, min(1, decimals)
    return diff, f" {unit}", min(1, decimals)


def _diff_magnitude(info: Dict[str, Any], diff: float) -> str:
    value, suffix, decimals = _diff_parts(info, diff)
    if suffix == "m":
        return format_hm(abs(value))
    return format_number(abs(value), decimals) + suffix


# --- describe.ts ------------------------------------------------------------------------------------

def vs_usual(b: Optional[Dict[str, Any]]) -> str:
    """well-above | above | within | below | well-below | unknown."""
    if not b or b.get("value") is None or b.get("status") == "unknown" or b.get("low") is None \
            or b.get("high") is None:
        return "unknown"
    if b["status"] == "above":
        return "well-above"
    if b["status"] == "below":
        return "well-below"
    if b["value"] > b["high"]:
        return "above"
    if b["value"] < b["low"]:
        return "below"
    return "within"


def _words(info: Dict[str, Any]) -> tuple:
    if info["kind"] == "time_of_day":
        return "later than", "earlier than"
    if info["kind"] == "duration":
        return "longer than", "shorter than"
    return "above", "below"


def describe_vs_usual(info: Dict[str, Any], b: Optional[Dict[str, Any]]) -> str:
    """'67 ms is well above your usual range (49–59 ms): a good sign.'"""
    if not b or b.get("value") is None:
        return "No value recorded for this day."
    where = vs_usual(b)
    if where == "unknown":
        return "Not enough history yet for a usual range: it needs at least 7 of the previous 28 days."
    value = format_metric_text(info, b["value"])
    rng = format_range(info, b.get("low"), b.get("high"))
    up, down = _words(info)
    good = b.get("good")
    tail = ": a good sign." if good is True else ": worth keeping an eye on." if good is False else "."
    return {
        "within": f"{value} is right in your usual range ({rng}).",
        "above": f"{value} is a little {up} your usual range ({rng}).",
        "below": f"{value} is a little {down} your usual range ({rng}).",
        "well-above": f"{value} is well {up} your usual range ({rng}){tail}",
        "well-below": f"{value} is well {down} your usual range ({rng}){tail}",
    }[where]


def diff_from_usual(info: Dict[str, Any], value: Any, baseline: Any) -> Optional[str]:
    """'8 ms above your usual 55 ms' / 'the same as your usual 55 ms'."""
    if value is None or baseline is None:
        return None
    diff = value - baseline
    magnitude = _diff_magnitude(info, diff)
    usual = format_metric_text(info, baseline)
    if re.fullmatch(r"0(\.0+)?[^0-9]*|0m", magnitude):
        return f"the same as your usual {usual}"
    up, down = _words(info)
    return f"{magnitude} {up if diff > 0 else down} your usual {usual}"


# --- text.ts ----------------------------------------------------------------------------------------

def _usual_sentence(items: List[Dict[str, str]], capitalize: bool = True) -> str:
    groups: Dict[str, List[str]] = {"up": [], "down": [], "in": []}
    for i in items:
        where = i["where"]
        if where in ("well-above", "above"):
            groups["up"].append(i["name"])
        elif where in ("well-below", "below"):
            groups["down"].append(i["name"])
        elif where == "within":
            groups["in"].append(i["name"])

    def verb(names: List[str]) -> str:
        return "are" if len(names) > 1 else "is"

    clauses = []
    if groups["up"]:
        clauses.append(f"{text.join(groups['up'])} {verb(groups['up'])} above your usual")
    if groups["down"]:
        clauses.append(f"{text.join(groups['down'])} {verb(groups['down'])} below your usual")
    if groups["in"]:
        pron = "their" if len(groups["in"]) > 1 else "its"
        clauses.append(f"{text.join(groups['in'])} {verb(groups['in'])} in {pron} usual range")
    if not clauses:
        return "Your usual ranges appear after a week of data."
    out = "; ".join(clauses)
    return (out[:1].upper() if capitalize else out[:1]) + out[1:] + "."


def hero_sentence(items: List[Dict[str, Any]]) -> str:
    """'Sleep and readiness are above your usual; activity is in its usual range.' (items: kind, score, where)"""
    labels = {kind: label for kind, _, label in SCORES}
    scored = [i for i in items if i.get("score") is not None]
    if not scored:
        return "No scores for this day yet. They appear after your ring syncs."
    return _usual_sentence([{"name": labels[i["kind"]].lower(), "where": i["where"]} for i in scored])


def measured_sentence(items: List[Dict[str, str]]) -> Optional[str]:
    """The verdict from the ring's measurements on a day without Oura's scores; None when nothing is known."""
    if not any(i["where"] != "unknown" for i in items):
        return None
    return "Oura's scores aren't in your data for this day. From your measurements: " + \
        _usual_sentence(items, False)


# --- the Today screen -------------------------------------------------------------------------------

def _json_bytes(value: Any) -> int:
    """The size of `value` as JSONResponse sends it: UTF-8, with quotes and control characters escaped."""
    return len(json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8"))


def _clip(s: Optional[str], limit: int) -> Optional[str]:
    """`s`, or as much of its start as takes `limit` bytes in the answer, then "…"."""
    if s is None or _json_bytes(s[:limit + 1]) - 2 <= limit:  # every character takes a byte or more
        return s
    size = end = 0
    while (size := size + _json_bytes(s[end]) - 2) <= limit:
        end += 1
    return s[:end] + "…"


def _within_limit(page: dict) -> dict:
    """`page`, with its largest TEXT_SECTIONS reduced to a line of text until it is at most MAX_ANSWER_BYTES."""
    sections = list(page["sections"])
    page = {**page, "sections": sections}
    while _json_bytes(page) > MAX_ANSWER_BYTES:
        whole = [i for i, s in enumerate(sections) if s["kind"] in TEXT_SECTIONS and len(s) > 2]
        if not whole:
            break
        i = max(whole, key=lambda i: _json_bytes(sections[i]))
        kind = sections[i]["kind"]
        sections[i] = {"kind": kind, "fallback": f"{kind.capitalize()}: too much text to show for this day."}
    return page


def value_kind(mid: str) -> str:
    """The axis a value is drawn on: duration, time_of_day or number."""
    kind = CATALOG[mid].kind
    return kind if kind in ("duration", "time_of_day") else "number"


def _item(mid: str, label: str, value: Any) -> Dict[str, Any]:
    info = _info(mid)
    display = format_metric_text(info, value)
    if value_kind(mid) == "time_of_day" and _finite(value):  # hours after midnight in [0, 24); bedtime is 18-based
        value = (18 + value if mid == "night.bedtime" or mid.endswith(".bedtime") else value) % 24
        display = format_clock(value)
    return {"id": mid, "label": label, "display": display, "value": value, "unit": info["unit"],
            "value_kind": value_kind(mid)}


def _hours_after_midnight(local: Optional[str]) -> Optional[float]:
    """The clock time of a local timestamp as hours after midnight, to the minute (as clockFromLocal shows it)."""
    try:
        t = datetime.fromisoformat(local)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None
    return round(t.hour + t.minute / 60, 4)


def _own(detail: dict) -> Dict[str, dict]:
    """The own scores (own_scores.block) that stand in where Oura's score is missing: only shown components of a
    ring-era day, so with the show switch off there are none and the verdict is unchanged."""
    block = detail.get("own_scores") or {}
    return {kind: block[kind] for kind, _, _ in SCORES
            if detail["scores"][kind]["score"] is None and block.get(kind)}


def _verdict(detail: dict, base: Dict[str, dict]) -> dict:
    scores, own = [], _own(detail)
    for kind, mid, label in SCORES:
        score = detail["scores"][kind]["score"]
        o = own.get(kind)
        if o:  # Oura's score always wins; ours fills only its gap, marked by its label, `source` and `note`
            mid, label, score = o["id"], f"{label} (own)", o["score"]
        b = base.get(mid)
        scores.append({
            "kind": kind, "id": mid, "label": label, "value": score,
            "display": format_number(score, 0) if score is not None else DASH,
            "baseline": b and b["baseline"], "low": b and b["low"], "high": b and b["high"],
            "vs_usual": vs_usual({**b, "value": score} if b else None), "good": b and b["good"],
            "value_kind": "number",
            **({"source": "own", "note": o["reason"] or ("Calibrating" if o["calibrating"] else None)} if o else {}),
        })
    items = [{"kind": s["kind"], "score": s["value"], "where": s["vs_usual"]} for s in scores]
    if own and any(s["value"] is not None for s in scores):  # heroSentence, with "sleep (own)" for ours
        sentence = _usual_sentence([{"name": s["label"].lower(), "where": s["vs_usual"]}
                                    for s in scores if s["value"] is not None])
    elif any(s["value"] is not None for s in scores):
        sentence = hero_sentence(items)
    else:
        sentence = measured_sentence([{"name": name, "where": vs_usual(base.get(mid))} for mid, name in MEASURED]) \
            or hero_sentence(items)
    level = detail.get("resilience")
    resilience = {"level": level, "label": level.capitalize()} if level else None
    return {"kind": "verdict", "fallback": sentence, "sentence": sentence, "scores": scores,
            "resilience": resilience}


def _night(detail: dict) -> dict:
    glance, metrics = detail["night"], detail["metrics"]
    if glance is None:
        return {"kind": "night", "fallback": "No night recorded for this day.", "bedtime_start": None,
                "bedtime_end": None, "stages": None, "items": []}
    items = []
    for mid, label, value in (
        ("night.total_sleep", "Asleep", glance["total_sleep_s"]),
        ("night.efficiency", "Efficiency", glance["efficiency"]),
        ("night.latency", "Fell asleep in", glance["latency_s"]),
        ("night.bedtime", "Bedtime", glance["bedtime_start"]),
        ("night.wake_time", "Wake time", glance["bedtime_end"]),
        ("night.lowest_heart_rate", "Lowest HR", metrics.get("night.lowest_heart_rate")),
        ("night.average_hrv", "Average HRV", metrics.get("night.average_hrv")),
    ):
        if value is None:
            continue
        if mid in ("night.total_sleep", "night.latency"):  # seconds here, not the catalog's unit
            items.append({"id": mid, "label": label, "display": format_hm(value / 60), "value": value, "unit": "s",
                          "value_kind": "duration"})
        elif mid in ("night.bedtime", "night.wake_time"):  # the local clock time, hours after midnight
            hours = _hours_after_midnight(value)
            if hours is not None:
                items.append({"id": mid, "label": label, "display": clock_from_local(value), "value": hours,
                              "unit": "h", "value_kind": "time_of_day"})
        else:
            items.append(_item(mid, label, value))
    asleep = glance["total_sleep_s"]
    fallback = (f"Last night: {clock_from_local(glance['bedtime_start'])} to {clock_from_local(glance['bedtime_end'])}"
                f", {format_hm(asleep / 60) + ' asleep' if asleep is not None else 'no sleep total'}.")
    stages = {key: glance[key] for key in ("deep_s", "rem_s", "light_s", "awake_s")}
    return {"kind": "night", "fallback": fallback, "bedtime_start": glance["bedtime_start"],
            "bedtime_end": glance["bedtime_end"], "stages": stages, "items": items}


def _spark(mid: str, day: date) -> Dict[str, Any]:
    start = day - timedelta(days=SPARK_DAYS - 1)
    # shortcut: 30 daily points, under MAX_POINTS, so nothing is bucketed; bucket once a series can be longer (API2).
    points = insights.baseline_series(mid, start.isoformat(), day.isoformat(), allow_own=CATALOG[mid].own)["points"]
    return {"start": start.isoformat(), "end": day.isoformat(), "v": [p["v"] for p in points],
            "low": [p["low"] for p in points], "high": [p["high"] for p in points]}


def partly_covered(detail: dict) -> tuple:
    """(note, sentence) for the active calories of a day with less than a full day's minutes; (None, None) otherwise."""
    covered = (detail.get("own_energy") or {}).get(energy.COVERED)
    if covered is None or covered >= energy.FULL_COVERED_MIN:
        return None, None
    hours = f"{covered // 60} h of data"
    return f"{OWN_NOTE}, from {hours}", f"From {hours}, so it is not compared with your usual range."


def _tiles(detail: dict, base: Dict[str, dict], day: date) -> dict:
    metrics, items = detail["metrics"], []
    own = {f"own.{k}": v for k, v in (detail.get("own_energy") or {}).items() if f"own.{k}" in base}
    metrics = {**metrics, **own}
    partly_note, partly_sentence = partly_covered(detail)
    counted = detail.get("health") or {}
    if metrics.get(HEALTH_STEPS) is None:
        metrics[HEALTH_STEPS] = counted.get("steps")
    for tid in (*TODAY_TILES, *own):
        if tid == "activity.steps" and metrics.get(tid) is None and (
                metrics[HEALTH_STEPS] is not None or all(v is None for v in _spark(tid, day)["v"])):
            tid = HEALTH_STEPS  # never one series: Health's steps have an id, a history and a usual range of their own
        fallback = TILE_FALLBACK.get(tid)
        source = fallback if metrics.get(tid) is None and fallback and metrics.get(fallback) is not None else tid
        spark = _spark(source, day)
        if source == tid and fallback and metrics.get(tid) is None and all(v is None for v in spark["v"]):
            source, spark = fallback, _spark(fallback, day)  # no value of its own in 30 days: the stand-in's
        if all(v is None for v in spark["v"]) and metrics.get(source) is None:
            continue  # no value in 30 days (e.g. stages, breath or steps on a ring-only day)
        info, value, b = _info(tid), metrics.get(source), base.get(source)
        note = "From raw readings" if source != tid else OWN_NOTE if tid in own else None
        info_source = _info(source)
        sentence = describe_vs_usual(info_source, b)
        if tid == "own.active_calories" and partly_note:  # the snapshot leaves such a day without a usual range
            note, sentence = partly_note, partly_sentence
        if tid == HEALTH_STEPS:
            note = HEALTH_NOTE
            if counted.get("so_far"):
                b, note, sentence = None, SO_FAR_NOTE, SO_FAR_SENTENCE
        low, high = (b["low"], b["high"]) if b else (None, None)
        items.append({
            "id": tid, "source": source, "label": OTHER_LABELS.get(tid) or TILE_LABELS[tid],
            "display": format_metric_text(info, value), "value": value, "unit": info["unit"],
            "value_kind": value_kind(tid),
            "vs_usual": vs_usual(b), "sentence": sentence,
            "diff": diff_from_usual(info_source, value, b and b["baseline"]),
            "baseline": b and b["baseline"], "low": low, "high": high,
            "usual": format_range(info, low, high) if low is not None and high is not None else None,
            "good": b and b["good"], "note": note, "spark": spark,
        })
    fallback = "; ".join(f"{t['label']} {t['display']}" for t in items) or "No key metrics for this day."
    return {"kind": "tiles", "fallback": fallback, "items": items}


def _alerts(day: date) -> Optional[dict]:
    found = insights.anomalies((day - timedelta(days=30)).isoformat(), day.isoformat())
    d = day.isoformat()
    event = next((e for e in found["events"] if e["start"] <= d <= e["end"]), None)
    # ids are checked against the catalogue before the top ALERTS are taken
    stood_out = sorted((a for a in found["anomalies"] if a["day"] == d and a["id"] in CATALOG),
                       key=lambda a: -abs(a["z"]))[:ALERTS]
    if event is None and not stood_out:
        return None
    items = []
    for a in stood_out:
        info = _info(a["id"])
        reasons = [f"after {_clip(t, MAX_LABEL)}" for t in a["tags"]] + \
            ([EVENT_TITLES.get(a["event"], a["event"]).lower()] if a["event"] else [])
        items.append({**_item(a["id"], CATALOG[a["id"]].label.replace(" (contributor)", ""), a["value"]),
                      "baseline": a["baseline"],
                      "usual": f"usual {format_metric_text(info, a['baseline'])}" if a["baseline"] is not None
                      else None,
                      "z": a["z"], "direction": a["direction"], "good": a["good"], "reasons": reasons[:MAX_ITEMS]})
    ev = None
    if event is not None:
        ev = {"kind": event["kind"], "title": EVENT_TITLES.get(event["kind"], EVENT_TITLES["poor_recovery"]),
              "start": event["start"], "end": event["end"], "days": event["days"],
              "summary": _clip(event["summary"], MAX_SENTENCE),
              "note": EVENT_NOTES.get(event["kind"])}
    lines = [f"{i['label']} {i['display']}" + (f" ({i['usual']})" if i["usual"] else "") for i in items]
    parts = ([f"{ev['title']}: {ev['summary']}"] if ev else []) + \
        (["Stood out: " + "; ".join(lines) + "."] if lines else [])
    return {"kind": "alerts", "fallback": " ".join(parts), "event": ev, "items": items}


def _week(day: date) -> dict:
    summary = insights.weekly_summary(day.isoformat())
    headline = _clip(summary["headline"], MAX_SENTENCE)
    return {"kind": "week", "fallback": headline, "week_start": summary["week_start"],
            "week_end": summary["week_end"], "headline": headline,
            "sentences": [_clip(s, MAX_SENTENCE) for s in summary["sentences"][:2]]}


def _tag(t: dict) -> dict:
    return {"label": _clip(t["label"], MAX_LABEL), "code": _clip(t["code"], MAX_LABEL),
            "time": clock_from_local(t["start_time"])}


def _tags(detail: dict) -> Optional[dict]:
    night, day = ([_tag(t) for t in detail[key][:MAX_ITEMS]] for key in ("night_tags", "tags"))
    if not night and not day:
        return None
    return {"kind": "tags", "fallback": "Tags: " + ", ".join(t["label"] for t in night + day), "night_tags": night,
            "tags": day}


def _title(s: str) -> str:
    t = s.replace("_", " ").strip()
    return t[:1].upper() + t[1:]


def _minutes(a: Optional[str], b: Optional[str]) -> Optional[float]:
    try:
        minutes = (datetime.fromisoformat(b) - datetime.fromisoformat(a)).total_seconds() / 60  # type: ignore
    except (TypeError, ValueError):
        return None
    return minutes if minutes > 0 else None


def _workouts(detail: dict) -> Optional[dict]:
    items = []
    # health.block and get_day have already left out what a source before it in this order holds too.
    from_health = [{**w, "intensity": None, "source": "health"} for w in (detail.get("health") or {}).get("workouts", [])]
    for w in detail["workouts"] + from_health:
        minutes = _minutes(w["start_time"], w["end_time"])
        activity, intensity = _clip(w["activity"], MAX_LABEL), _clip(w["intensity"], MAX_LABEL)
        source = {"source": w["source"]} if "source" in w else {}
        details = [
            _title(intensity) if intensity else None,
            format_hm(minutes) if minutes else None,
            f"{format_number(w['calories'])} kcal" if w["calories"] is not None else None,
            f"{format_number(w['distance'] / 1000, 1)} km" if w["distance"] else None,
        ]
        items.append({"label": _title(activity or "Workout") + (" (Apple Health)" if source else ""), "intensity": intensity,
                      "start_time": w["start_time"], "end_time": w["end_time"],
                      "time": clock_from_local(w["start_time"]),
                      "minutes": round(minutes, 1) if minutes else None, "calories": w["calories"],
                      "distance_m": w["distance"], "display": " · ".join(x for x in details if x),
                      "value_kind": "duration", **source})
    if not detail["workouts"]:
        for w in (detail.get("own_energy") or {}).get("workouts") or []:
            bpm = w["average_heart_rate"]
            items.append({"label": f"Active bout ({OWN_NOTE.lower()})", "intensity": None,
                          "start_time": w["start_time"], "end_time": w["end_time"],
                          "time": clock_from_local(w["start_time"]), "minutes": w["minutes"], "calories": None,
                          "distance_m": None, "value_kind": "duration", "source": "own",
                          "display": " · ".join([format_hm(w["minutes"]), f"{format_number(w['average_met'], 1)} MET",
                                                 *([f"{bpm} bpm"] if bpm is not None else [])])})
    if not items:
        return None
    if from_health:  # several sources: in the day's order
        items.sort(key=lambda i: (i["start_time"] is None, i["start_time"]))
    items = items[:MAX_ITEMS]
    return {"kind": "workouts", "fallback": "Workouts: " + ", ".join(i["label"] for i in items), "items": items}


def _freshness(ring: Optional[dict], last_day: str) -> dict:
    """When the data was last brought up to date: the rings' newest upload and record, else the last data day."""
    rings = (ring or {}).get("rings") or []
    uploads = [r["last_upload_at_ms"] for r in rings if r["last_upload_at_ms"] is not None]
    records = [r["last_record_local"] for r in rings if r["last_record_local"]]
    last_record = max(records) if records else None
    if last_record:
        shown = f"Data up to {text.day(date.fromisoformat(last_record[:10]))}, {clock_from_local(last_record)}"
    else:
        shown = f"Data up to {text.day(date.fromisoformat(last_day))}"
    return {"server_time_ms": (ring or {}).get("server_time_ms"),
            "last_upload_at_ms": max(uploads) if uploads else None, "last_record_local": last_record,
            "data_last_day": last_day, "text": shown}


def today(day: str, ring: Optional[dict]) -> dict:
    """
    The Today screen for `day` ('latest' or YYYY-MM-DD, already checked). `ring` is ring.service.freshness(),
    or None when there is no ring. Raises data_api.NotFound when there is no data for the day (get_day comes
    first, so every later read has data).
    """
    detail = data_api.get_day(day)
    d = date.fromisoformat(detail["day"])
    ids = sorted({mid for _, mid, _ in SCORES} | {mid for mid, _ in MEASURED} | set(TODAY_TILES)
                 | set(TILE_FALLBACK.values()))
    base = {b["id"]: b for b in insights.baselines(d.isoformat(), ids)["metrics"]}
    own_ids = sorted(o["id"] for o in _own(detail).values())
    if detail["own_energy"]:
        own_ids += energy.shown_metrics()
    if detail["metrics"]["activity.steps"] is None:
        own_ids.append(HEALTH_STEPS)
    if own_ids:  # the own scores' (and calories') usual range is their own history, never Oura's (design 6.1)
        base.update({b["id"]: b for b in insights.baselines(d.isoformat(), own_ids, allow_own=True)["metrics"]})
    rng = data_api.metrics_overview()["data_range"]  # None when the only rows are workouts, resilience or sessions
    last_day = rng["last"] if rng else detail["day"]
    sections = [_verdict(detail, base), _night(detail), _tiles(detail, base, d), _alerts(d), _week(d),
                _tags(detail), _workouts(detail)]
    return _within_limit({
        "contract": CONTRACT,
        "day": detail["day"],
        "prev_day": detail["prev_day"],
        "next_day": detail["next_day"],
        "freshness": _freshness(ring, last_day),
        "sections": [s for s in sections if s is not None],
    })
