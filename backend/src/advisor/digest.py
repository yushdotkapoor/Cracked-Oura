"""
"Digest" mode for models without tool support: a compact, precomputed text summary of the
user's recent data that goes into the prompt instead of tool calls.

Sections (each skipped when its source is unavailable): the last 14 days of key metrics,
today's baselines, the weekly summary, the strongest tag effects, recent tags and patterns.
"""
from __future__ import annotations

import logging
import math
from datetime import date, timedelta
from typing import Any, Callable, List, Optional

logger = logging.getLogger("Advisor.digest")

DIGEST_LIMIT_CHARS = 9000

TABLE_METRICS = (
    ("sleep.score", "Sleep"),
    ("readiness.score", "Ready"),
    ("activity.score", "Activ"),
    ("night.average_hrv", "HRV ms"),
    ("night.lowest_heart_rate", "RHR bpm"),
    ("night.total_sleep", "Sleep h"),
    ("night.deep_sleep", "Deep h"),
    ("night.efficiency", "Eff %"),
    ("readiness.temperature_deviation", "Temp °C"),
    ("activity.steps", "Steps"),
)


def _fmt(value: Any, decimals: int) -> str:
    if value is None or (isinstance(value, float) and math.isnan(value)):
        return "-"
    if decimals <= 0:
        return str(int(round(float(value))))
    return f"{float(value):.{decimals}f}"


def _section(title: str, build: Callable[[], Optional[str]]) -> Optional[str]:
    try:
        body = build()
    except Exception as e:  # a missing or broken data module must not break the answer
        logger.info("Digest section %r skipped: %s", title, type(e).__name__)
        return None
    return f"## {title}\n{body.strip()}" if body and body.strip() else None


def _recent_table(start: date, end: date) -> str:
    from backend.src.metric_catalog import CATALOG, load_daily

    ids = [mid for mid, _ in TABLE_METRICS]
    df = load_daily(ids, start, end)
    header = "| Day | " + " | ".join(label for _, label in TABLE_METRICS) + " |"
    lines = [header, "|" + "---|" * (len(TABLE_METRICS) + 1)]
    for day, row in df.iterrows():
        cells = [_fmt(row[mid], CATALOG[mid].decimals) for mid in ids]
        lines.append(f"| {day.isoformat()} {day.strftime('%a')} | " + " | ".join(cells) + " |")
    return "\n".join(lines)


def _baselines(day: date) -> Optional[str]:
    from backend.src import insights

    result = insights.baselines(day)
    lines = []
    for r in result.get("metrics", []):
        if r.get("value") is None:
            continue
        unit = f" {r['unit']}" if r.get("unit") else ""
        lines.append(
            f"- {r.get('label')}: {r.get('value')}{unit} (usual {r.get('baseline')}, range "
            f"{r.get('low')}-{r.get('high')}, {r.get('status')})"
        )
    return f"For {result.get('day', day.isoformat())}:\n" + "\n".join(lines) if lines else None


def _weekly() -> Optional[str]:
    from backend.src import insights

    result = insights.weekly_summary(None)
    sentences = result.get("sentences") or []
    head = result.get("headline") or ""
    period = f"Week {result.get('week_start')} to {result.get('week_end')}"
    return "\n".join([period, head, *[f"- {s}" for s in sentences[:8]]])


def _tag_effects(start: date, end: date) -> Optional[str]:
    from backend.src import insights

    result = insights.tag_impact(start, end)
    lines = []
    for tag in result.get("tags", [])[:6]:
        effects = [e for e in tag.get("effects", []) if e.get("confidence") in ("high", "medium")][:3]
        for e in effects:
            unit = f" {e['unit']}" if e.get("unit") else ""
            lines.append(
                f"- {tag.get('label')} (logged {tag.get('count')}x): {e.get('label')} "
                f"{e.get('with_mean')}{unit} with vs {e.get('without_mean')}{unit} without "
                f"(diff {e.get('diff')}, {e.get('confidence')} confidence)"
            )
    return "\n".join(lines) or "No tag has a clear effect yet."


def _recent_tags(start: date, end: date) -> Optional[str]:
    from backend.src.metric_catalog import load_tag_events

    tags = load_tag_events(start, end)
    if tags.empty:
        return "None logged."
    return "\n".join(
        f"- {row.day.isoformat()}: {row.label} (affects the night of {row.night_day.isoformat()})"
        for row in tags.itertuples()
    )


def _patterns(start: date, end: date) -> Optional[str]:
    from backend.src import insights

    result = insights.anomalies(start, end)
    events = result.get("events") or []
    lines = [f"- {e.get('start')} to {e.get('end')}: {e.get('summary')}" for e in events[:6]]
    return "\n".join(lines) or "Nothing unusual."


def build_digest(today: Optional[date] = None) -> str:
    from backend.src.metric_catalog import data_range

    rng = data_range()
    if rng is None:
        return "No health data has been imported yet."
    first, last = rng
    recent_start = max(first, last - timedelta(days=13))
    year_start = max(first, last - timedelta(days=364))
    sections: List[Optional[str]] = [
        f"Data covers {first.isoformat()} to {last.isoformat()}. Units: scores 0-100, HRV ms, "
        "RHR = lowest night heart rate in bpm, sleep in hours, temperature = deviation from the "
        "user's baseline in °C. Sleep/readiness/night values belong to the morning the user woke up.",
        _section("Last 14 days", lambda: _recent_table(recent_start, last)),
        _section("Latest day vs personal baseline (median of the previous 28 days)",
                 lambda: _baselines(last)),
        _section("Weekly summary", _weekly),
        _section("Tag effects (last year)", lambda: _tag_effects(year_start, last)),
        _section("Tags logged in the last 14 days", lambda: _recent_tags(recent_start, last)),
        _section("Patterns in the last 30 days",
                 lambda: _patterns(max(first, last - timedelta(days=29)), last)),
    ]
    text = "\n\n".join(s for s in sections if s)
    if len(text) > DIGEST_LIMIT_CHARS:
        text = text[:DIGEST_LIMIT_CHARS] + "\n…(digest shortened)"
    return text
