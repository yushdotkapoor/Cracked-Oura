"""
Insights engine: personal baselines, anomalies and multi-day events, tag impact and a
deterministic weekly summary. Pure pandas/numpy.

Every function returns a JSON-ready dict (the phone's /api/app/v1 screens build on them). Dates may be
given as datetime.date or 'YYYY-MM-DD' strings; `ids` as a list or a comma-separated string.
Invalid parameters raise InsightsError (a ValueError); an empty database gives empty results.

    from backend.src import insights
    insights.weekly_summary()["headline"]
    insights.tag_impact(start=date(2026, 1, 1), end=date(2026, 6, 30))

Thresholds live in backend/src/insights/constants.py. Data is read through
backend.src.metric_catalog and cached until the database file changes.
"""
from .anomaly import anomalies
from .baseline import baseline_series, baselines
from .constants import KEY_METRICS
from .data import InsightsError, invalidate_cache
from .summary import weekly_summary
from .tags import tag_impact

__all__ = [
    "InsightsError",
    "KEY_METRICS",
    "anomalies",
    "baseline_series",
    "baselines",
    "invalidate_cache",
    "tag_impact",
    "weekly_summary",
]
