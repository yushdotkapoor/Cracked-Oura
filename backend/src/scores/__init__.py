"""
The own scores (current SCORE_VERSION; activity: ACTIVITY_VERSION): pure functions on plain-dict nights. This module
is the interface the agreement script loads (devtools/score_agreement.py, class Scores): version, features, score,
candidate, activity_days and activity_version.
"""

from datetime import date

from . import activity, readiness, sleep
from .constants import ACTIVITY_VERSION, SCORE_VERSION
from .night import features
from .sleepwake import candidate

__all__ = ["version", "features", "score", "candidate", "activity_days", "activity_version"]


def version() -> str:
    """Sleep and readiness."""
    return SCORE_VERSION


def activity_version() -> str:
    return ACTIVITY_VERSION


def score(kind: str, day: date, nights: dict) -> tuple:
    """(score or None, {contributor: value}) of kind "sleep" or "readiness" for `day`, nights {day: features};
    or kind "activity", nights {day: activity measures} (activity_days)."""
    return {"sleep": sleep.score, "readiness": readiness.score, "activity": activity.score}[kind](day, nights)


activity_days = activity.days
