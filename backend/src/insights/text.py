"""Plain-English formatting of metric values, differences and dates for summaries."""
from __future__ import annotations

from datetime import date
from typing import Iterable, List

from backend.src.metric_catalog import CATALOG

# How metrics are named inside a sentence ("Your HRV averaged ...").
SHORT_NAMES = {
    "sleep.score": "sleep score",
    "readiness.score": "readiness",
    "activity.score": "activity score",
    "night.average_hrv": "HRV",
    "night.lowest_heart_rate": "resting heart rate",
    "night.average_heart_rate": "average night heart rate",
    "night.total_sleep": "total sleep",
    "night.deep_sleep": "deep sleep",
    "night.rem_sleep": "REM sleep",
    "night.light_sleep": "light sleep",
    "night.efficiency": "sleep efficiency",
    "night.latency": "time to fall asleep",
    "readiness.temperature_deviation": "body temperature",
    "body.skin_temp_deviation": "body temperature",
    "body.skin_temp": "night skin temperature",
    "night.lowest_hr_raw": "resting heart rate",
    "night.average_breath": "breathing rate",
    "activity.steps": "steps",
    "sleep.average_spo2": "blood oxygen",
    "stress.stress_high": "high-stress time",
}

# Phrases for a key metric being worse / better than usual (for event summaries).
WORSE = {
    "night.average_hrv": "lower HRV",
    "night.lowest_heart_rate": "a higher resting heart rate",
    "night.lowest_hr_raw": "a higher resting heart rate",
    "night.total_sleep": "less sleep",
    "sleep.score": "lower sleep scores",
    "night.deep_sleep": "less deep sleep",
    "night.rem_sleep": "less REM sleep",
    "night.efficiency": "more restless sleep",
    "night.latency": "taking longer to fall asleep",
    "activity.score": "lower activity scores",
    "activity.steps": "fewer steps",
}
BETTER = {
    "night.average_hrv": "higher HRV",
    "night.lowest_heart_rate": "a lower resting heart rate",
    "night.lowest_hr_raw": "a lower resting heart rate",
    "night.total_sleep": "more sleep",
    "sleep.score": "higher sleep scores",
    "night.deep_sleep": "more deep sleep",
    "night.rem_sleep": "more REM sleep",
    "night.efficiency": "more efficient sleep",
    "night.latency": "falling asleep faster",
}


def name(mid: str) -> str:
    if mid in SHORT_NAMES:
        return SHORT_NAMES[mid]
    label = CATALOG[mid].label
    return label if label[:3].isupper() else label[0].lower() + label[1:]


def _hours_minutes(hours: float) -> str:
    total = int(round(abs(hours) * 60))
    h, m = divmod(total, 60)
    if h == 0:
        return f"{m} min"
    return f"{h} h {m:02d} min"


def value(mid: str, v: float) -> str:
    """A value as people read it: '52 ms', '7 h 12 min', '9,450 steps', '+0.4 °C', '23:15'."""
    m = CATALOG[mid]
    if m.kind == "time_of_day":
        origin = 18 if mid == "night.bedtime" else 0
        minutes = int(round((v + origin) * 60)) % (24 * 60)
        return f"{minutes // 60:02d}:{minutes % 60:02d}"
    if m.unit == "h":
        return _hours_minutes(v)
    if m.unit == "min":
        return f"{v:.0f} min"
    if m.unit == "°C" and "deviation" in mid:
        return f"{0.0 if abs(v) < 0.05 else v:+.1f} °C"
    if m.unit == "°C":
        return f"{v:.1f} °C"
    if m.unit == "%":
        return f"{v:.{m.decimals}f}%"
    if mid == "activity.steps":
        return f"{v:,.0f} steps"
    if m.unit == "/min":
        return f"{v:.{m.decimals}f} breaths/min"
    if m.unit == "":
        return f"{v:,.{m.decimals}f}"
    return f"{v:,.{m.decimals}f} {m.unit}"


def amount(mid: str, d: float) -> str:
    """The size of a difference, unsigned: '12 min', '3 points', '1,200 steps', '0.3 °C'."""
    m = CATALOG[mid]
    d = abs(d)
    if m.kind == "time_of_day" or m.unit == "h":
        return _hours_minutes(d)
    if m.unit == "min":
        return f"{d:.0f} min"
    if m.unit == "°C":
        return f"{d:.1f} °C"
    if m.unit == "%" or m.kind == "score" or (m.unit == "" and mid != "activity.steps" and m.decimals == 0):
        n = round(d)
        return f"{n:.0f} point" + ("" if n == 1 else "s")
    if mid == "activity.steps":
        return f"{d:,.0f} steps"
    if m.unit == "/min":
        return f"{d:.1f} breaths/min"
    return f"{d:,.{m.decimals}f} {m.unit}".strip()


def is_negligible(mid: str, d: float) -> bool:
    """True when a difference rounds to nothing in the units we'd print it in."""
    text = amount(mid, d)
    return text.startswith("0 ") or text in ("0 min", "0.0 °C", "0 points")


def day(d: date) -> str:
    return f"{d:%a}, {d:%b} {d.day}"


def span(a: date, b: date) -> str:
    if a == b:
        return f"{a:%b} {a.day}"
    if (a.year, a.month) == (b.year, b.month):
        return f"{a:%b} {a.day}–{b.day}"
    return f"{a:%b} {a.day}–{b:%b} {b.day}"


def join(items: Iterable[str]) -> str:
    items: List[str] = [i for i in items if i]
    if len(items) <= 1:
        return "".join(items)
    return ", ".join(items[:-1]) + " and " + items[-1]


def times(n: int) -> str:
    return {1: "once", 2: "twice"}.get(n, f"{n} times")
