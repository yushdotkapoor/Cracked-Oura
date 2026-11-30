"""
Data API routes: thin wrappers around backend.src.data_api (which has the details and the
response shapes). Every route here sits behind the auth middleware like the rest of /api.
"""
from typing import Callable, Optional

from fastapi import APIRouter, HTTPException

from .. import data_api

router = APIRouter()


def _call(fn: Callable, *args):
    try:
        return fn(*args)
    except data_api.InvalidInput as e:
        raise HTTPException(status_code=400, detail=str(e))
    except data_api.NotFound as e:
        raise HTTPException(status_code=404, detail=str(e))


@router.get("/api/metrics")
def get_metrics():
    """The metric catalogue (ids, labels, units, categories) and the range of days with data."""
    return _call(data_api.metrics_overview)


@router.get("/api/metrics/series")
def get_metric_series(ids: Optional[str] = None, start: Optional[str] = None, end: Optional[str] = None,
                      agg: Optional[str] = None):
    """Daily (or weekly/monthly mean) values: ?ids=a,b&start=YYYY-MM-DD&end=YYYY-MM-DD&agg=day|week|month."""
    return _call(data_api.series, ids, start, end, agg)


@router.get("/api/day/{day}")
def get_day(day: str):
    """Scores, contributors, metrics, main night, tags and workouts of one day (YYYY-MM-DD or 'latest')."""
    return _call(data_api.get_day, day)


@router.get("/api/nights/{day}")
def get_night(day: str):
    """The sleep sessions ending on a day (YYYY-MM-DD or 'latest') with hypnogram, HR, HRV and movement."""
    return _call(data_api.get_night, day)


@router.get("/api/tags")
def get_tags(start: Optional[str] = None, end: Optional[str] = None):
    """Tags logged between start and end (all by default) and a per-tag summary."""
    return _call(data_api.list_tags, start, end)


@router.get("/api/import/report")
def get_import_report():
    """What the last import found per file (names and counts only)."""
    return _call(data_api.import_report)
