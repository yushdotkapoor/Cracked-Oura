"""
Insights engine: personal baselines, anomalies and multi-day events, correlations, tag impact,
period comparison and a deterministic weekly summary. Pure pandas/numpy.

Every function returns the same JSON-ready dict as its /api/insights endpoint. Dates may be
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
from .comparison import compare
from .constants import KEY_METRICS
from .correlate import correlation, correlations
from .data import InsightsError, invalidate_cache
from .summary import weekly_summary
from .tags import tag_impact

__all__ = [
    "InsightsError",
    "KEY_METRICS",
    "anomalies",
    "baseline_series",
    "baselines",
    "compare",
    "correlation",
    "correlations",
    "invalidate_cache",
    "tag_impact",
    "weekly_summary",
]
