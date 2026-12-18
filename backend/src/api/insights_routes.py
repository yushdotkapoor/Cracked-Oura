"""
Insights API: /api/insights/*. Thin wrappers over backend.src.insights (the advisor calls the
same functions directly). Every route is behind the auth middleware like the rest of /api.

Query parameters are taken as strings and validated by the engine, so any bad value is a 400
with {"detail": "..."}. Defaults: end = last data day, start = 90 days earlier (anomalies: 60).
"""
from typing import Callable, Optional

from fastapi import APIRouter, HTTPException

from backend.src import insights
from backend.src.insights import InsightsError

router = APIRouter(prefix="/api/insights", tags=["insights"])


def _run(fn: Callable, *args, **kwargs) -> dict:
    try:
        return fn(*args, **kwargs)
    except InsightsError as e:
        raise HTTPException(status_code=400, detail=str(e)) from None


# Sync handlers: FastAPI runs them in its thread pool, so the numpy work never blocks the event loop.

@router.get("/baselines")
def get_baselines(day: Optional[str] = None, ids: Optional[str] = None):
    return _run(insights.baselines, day, ids, allow_own=True)  # the own scores' baselines (design 6.1)


@router.get("/baseline-series")
def get_baseline_series(id: Optional[str] = None, start: Optional[str] = None, end: Optional[str] = None):
    return _run(insights.baseline_series, id, start, end, allow_own=True)  # and their history


@router.get("/anomalies")
def get_anomalies(start: Optional[str] = None, end: Optional[str] = None, min_z: Optional[str] = None,
                  limit: Optional[str] = None):
    return _run(insights.anomalies, start, end, min_z, limit)


@router.get("/correlations")
def get_correlations(target: Optional[str] = None, start: Optional[str] = None, end: Optional[str] = None,
                     lag: Optional[str] = None):
    return _run(insights.correlations, target, start, end, lag)


@router.get("/correlation")
def get_correlation(x: Optional[str] = None, y: Optional[str] = None, lag: Optional[str] = None,
                    start: Optional[str] = None, end: Optional[str] = None):
    return _run(insights.correlation, x, y, start, end, lag)


@router.get("/tags")
def get_tag_impact(start: Optional[str] = None, end: Optional[str] = None, ids: Optional[str] = None):
    return _run(insights.tag_impact, start, end, ids)


@router.get("/compare")
def get_compare(a_start: Optional[str] = None, a_end: Optional[str] = None, b_start: Optional[str] = None,
                b_end: Optional[str] = None, ids: Optional[str] = None):
    return _run(insights.compare, a_start, a_end, b_start, b_end, ids)


@router.get("/summary")
def get_summary(week_end: Optional[str] = None):
    return _run(insights.weekly_summary, week_end)
