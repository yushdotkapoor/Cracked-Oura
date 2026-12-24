"""
The phone app's read-only facade, /api/app/v1/ (native-app plan, WP-DASH-API).

    GET /today?day=latest|YYYY-MM-DD   the Today screen as ordered sections (backend/src/app_view.py)
    GET /night/{latest|YYYY-MM-DD}?session=N             the Sleep tab (backend/src/app_detail.py)
    GET /metric/{id}?end=latest|YYYY-MM-DD&days=30|90|365  a metric's detail screen
    GET /week?week_end=latest|YYYY-MM-DD                 the Trends tab's week
    GET /metrics                                         the Trends tab's grouped catalogue

Rules for every route here:

- GET only, on exact paths. Any other path or method under the prefix is 404 `not_found` (the catch-all at
  the end), so no trailing-slash redirect is ever sent: the app refuses redirects.
- No route declares a parameter model: `day` is read and checked here, so FastAPI never answers a 422 that
  echoes input. Every error is fixed JSON {"detail", "code"} holding no part of the request (the ring_error
  pattern); an unexpected failure is the fixed 500 `internal`, logged by class and frames only.
- Every body carries `contract: 1`. Changes are additive; a breaking one goes to /api/app/v2.
- The error codes are the contract the app acts on:
    400 `bad_day`, `bad_query`  the request was wrong (the app's bug, never the data's);
    404 `no_data`    no data yet (an empty database), or none for that day or session: the app shows its
                     empty state. /today and /night answer it for a day without data; /metric and /week answer
                     200 for any day once the database has data, with empty content outside it (null values,
                     stats count 0, "No data for this week."), and 404 `no_data` only on an empty database;
    404 `not_found` (also a metric id the catalogue lacks), or 403 `scope` from the middleware: the server or
                     the app needs an update;
    500 `internal`   a server fault; try again later.
- Credentials: the dashboard token (`cod1_`, which may GET only the paths in auth._DASHBOARD_ENDPOINTS),
  the session and the launch token. A ring device token (`cor1_`) gets 403 `scope` from the middleware.
"""
from __future__ import annotations

import logging
import re
import traceback
from datetime import date
from typing import Optional

from fastapi import APIRouter, Request
from fastapi.responses import JSONResponse

from backend.src import app_detail, app_view, data_api, energy, own_scores
from backend.src.metric_catalog import HEALTH_STEPS, SHARED
from backend.src.ring import service
from backend.src.ring.errors import RingError

logger = logging.getLogger("AppAPI")

PREFIX = "/api/app/v1"
_DAY_RE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
_ALL_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE"]
# code -> (status, fixed text)
ERRORS = {
    "bad_day": (400, "The day must be 'latest' or a date as YYYY-MM-DD."),
    "bad_query": (400, "A query parameter is not valid."),
    "no_data": (404, "No data for this day."),
    "not_found": (404, "Not found."),
    "internal": (500, "Internal error."),
}

router = APIRouter(prefix=PREFIX, include_in_schema=False)


def app_error(code: str) -> JSONResponse:
    status, detail = ERRORS[code]
    return JSONResponse({"detail": detail, "code": code}, status_code=status)


def _one(request: Request, name: str, default: str) -> Optional[str]:
    """The one `name` parameter (absent: `default`); None when it is given more than once."""
    given = request.query_params.getlist(name)
    return None if len(given) > 1 else given[0] if given else default


def _day(request: Request, name: str = "day") -> Optional[str]:
    """
    'latest' or a valid YYYY-MM-DD between data_api.MIN_DAY and MAX_DAY (as data_api accepts) from the one
    `name` parameter (absent: 'latest'); None when malformed or out of range.
    """
    day = _one(request, name, "latest")
    return None if day is None else _check_day(day)


def _check_day(day: str) -> Optional[str]:
    if day == "latest":
        return day
    if not _DAY_RE.fullmatch(day):
        return None
    try:
        parsed = date.fromisoformat(day)
    except ValueError:
        return None
    return day if data_api.MIN_DAY <= parsed <= data_api.MAX_DAY else None


def _freshness() -> Optional[dict]:
    """The ring's side of freshness, read without key or device files; None without a role or while busy."""
    try:
        return service.freshness()
    except RingError:
        return None


def _answer(what: str, build) -> JSONResponse:
    """The body `build()` makes, or the fixed error for its failure."""
    try:
        return JSONResponse(build())
    except data_api.NotFound:
        return app_error("no_data")
    except Exception as e:
        # The class and the frames only: an exception message could repeat input.
        where = "".join(traceback.format_tb(e.__traceback__)[-3:])
        logger.error("The %s failed (%s).\n%s", what, e.__class__.__name__, where)
        return app_error("internal")


# Plain `def`: FastAPI runs them in a worker thread, so the database and numpy work never block the event loop.
@router.get("/today")
def get_today(request: Request) -> JSONResponse:
    day = _day(request)
    if day is None:
        return app_error("bad_day")
    return _answer("Today screen", lambda: app_view.today(day, _freshness()))


@router.get("/night/{day}")
def get_night(request: Request) -> JSONResponse:
    day = _check_day(request.path_params["day"])
    if day is None:
        return app_error("bad_day")
    session = request.query_params.getlist("session")  # absent: the main session
    if len(session) > 1 or (session and not re.fullmatch(r"0|[1-9][0-9]?", session[0])):
        return app_error("bad_query")
    return _answer("Sleep screen", lambda: app_detail.night(day, int(session[0]) if session else None))


@router.get("/metric/{metric_id}")
def get_metric(request: Request) -> JSONResponse:
    metric_id = request.path_params["metric_id"]
    # An own score has a screen only while the owner shows it (own ids stay out of the app's list).
    # Activity is measured, not scored yet: no screen even when shown.
    scored = own_scores.shown() & set(own_scores.SCORED)
    own = {f"own.{k}_score" for k in scored} | set(energy.shown_metrics())
    if metric_id not in SHARED and metric_id not in own and metric_id != HEALTH_STEPS:
        return app_error("not_found")
    end, days = _day(request, "end"), _one(request, "days", "30")
    if end is None:
        return app_error("bad_day")
    if days not in [str(n) for n in app_detail.METRIC_DAYS]:
        return app_error("bad_query")
    return _answer("metric screen", lambda: app_detail.metric(metric_id, end, int(days)))


@router.get("/week")
def get_week(request: Request) -> JSONResponse:
    week_end = _day(request, "week_end")
    if week_end is None:
        return app_error("bad_day")
    return _answer("week screen", lambda: app_detail.week(week_end))


@router.get("/metrics")
def get_metrics() -> JSONResponse:
    return _answer("metric list", app_detail.metrics)


# The bare prefix too: without it Starlette would redirect /api/app/v1 to /api/app/v1/.
@router.api_route("", methods=_ALL_METHODS)
@router.api_route("/{rest:path}", methods=_ALL_METHODS)
def not_found() -> JSONResponse:
    return app_error("not_found")
